import ../backend
import std/tables
import ./widgets

type
  NativeRenderer* = Renderer[State]
  NativeState* = State
  NativeLease* = Lease
  NativeTarget* = FloatTarget
  ChildKind = enum
    ckValue
    ckNested

  Child = object
    case kind: ChildKind
    of ckValue:
      value: int
    of ckNested:
      nested: ref NativeTableState

  Entries = object
    children: Table[int16, seq[Child]]
    roots: seq[Child]
    ready: bool

  NativeTableState* = ref object
    entries: OrderedTable[int8, Entries]
    generations: Table[int8, uint64]

  NativeDrawingState* = ref DrawingState
  DrawingState = object
    marker {.align: 32.}: byte
    case active: bool
    of true:
      session: Lease
    of false:
      title: string

  Control = ref object of Widget

  Button* = ref object of Control
    lease: Lease

  PrivateWidget = ref object of Widget

method captionLength*(widget: Widget): int {.base, raises: [].} =
  widget.caption.len

method captionLength*(widget: PrivateWidget): int {.raises: [].} =
  widget.caption.len + 10

proc privateWidget*(): PrivateWidget =
  PrivateWidget(caption: "private")

proc privateWidgets*(): seq[PrivateWidget] =
  @[privateWidget()]

proc inspectPrivateWidget*(callback: proc(widget: PrivateWidget) {.nimcall.}) =
  callback(privateWidget())

proc newInternalWidget*(): Widget =
  privateWidget()

proc `=destroy`(state: var DrawingState) =
  if state.active:
    reset(state.session)
  else:
    reset(state.title)

proc `=copy`(dest: var DrawingState, source: DrawingState) {.error.}
proc `=dup`(source: DrawingState): DrawingState {.error.}

proc newButton*(caption: string): Button =
  Button(caption: caption, lease: newLease())

proc widgetCaption*(widget: Widget = nil): string =
  if widget != nil:
    result = widget.caption

proc missingStates*(drawing: NativeDrawingState = nil; widget: Widget = nil): bool =
  drawing == nil and widget == nil

proc explicitNilChoice*(drawing: NativeDrawingState = nil): int = 1
proc explicitNilChoice*(drawing: typeof(nil)): int = 2

proc ambiguousNilChoice*(drawing: NativeDrawingState = nil): int = 1
proc ambiguousNilChoice*(widget: Widget = nil): int = 2

type PlainRef* = ref object
proc ordinaryNilChoice*(drawing: NativeDrawingState = nil): int = 1
proc ordinaryNilChoice*(plain: PlainRef): int = 2

proc buttonLeaseLabel*(button: Button): string =
  button.lease.label

proc newRenderer*(): NativeRenderer =
  result = NativeRenderer(state: newState())
  backend.`enabled=`(result, true)
  doAssert backend.enabled(result)

proc newNativeState*(): NativeState =
  newState()

proc newNativeLease*(): NativeLease =
  newLease()

proc newNativeDrawingState*(): NativeDrawingState =
  NativeDrawingState(marker: 7, active: true, session: newLease())

proc drawingStateLabel*(state: NativeDrawingState): string =
  doAssert state.marker == 7
  doAssert cast[uint](state) mod 32 == 0
  if state.active: state.session.label else: state.title

proc withDrawingState*(callback: proc(state: NativeDrawingState) {.nimcall, raises: [].}) =
  let state = newNativeDrawingState()
  callback(state)

proc leaseLabel*(lease: NativeLease): string =
  lease.label()

proc stateLabel*(state: NativeState): string =
  state.label()

proc renameState*(state: var NativeState, text: string) =
  state.rename(text)

proc consumeState*(state: sink NativeState): string =
  state.label()

proc releasedCount*(): int =
  releaseCount()

proc presentationTarget*(): NativeTarget =
  target()

proc targetArea*(target: NativeTarget): float32 =
  area(target)

proc newNativeTableState*(): NativeTableState =
  new(result)
  result.entries[1] = Entries(roots: @[Child(kind: ckValue, value: 1)])
  result.generations[1] = 1

proc tableValue*(state: NativeTableState, key: int): string {.raises: [].} =
  if state.generations.getOrDefault(key.int8) == 1:
    result = "one"

iterator tableKeys*(state: NativeTableState): int8 {.raises: [].} =
  for key in state.entries.keys:
    yield key
