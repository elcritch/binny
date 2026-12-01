import opaque_abi

static:
  doAssert not declared(PlatformGraphicsState)
  doAssert not compiles(default(NativeRenderer).state)
  doAssert not compiles(default(NativeState).graphics)
  doAssert not compiles(default(NativeTarget).width)
  doAssert not compiles(default(NativeTableState).entries)
  doAssert not declared(DrawingState)
  doAssert not compiles(block:
    var original, other: NativeDrawingState
    original[] = other[]
  )
  doAssert not declared(Control)
  doAssert not declared(PrivateWidget)
  doAssert not declared(privateWidget)
  doAssert not declared(privateWidgets)
  doAssert not declared(inspectPrivateWidget)
  doAssert binnyOpaqueBaseType(Button) is Widget
  doAssert not compiles(binnyOpaqueBaseType(Widget))
  doAssert not compiles(default(Widget).caption)
  doAssert not compiles(buttonLeaseLabel(default(Widget)))

proc exercise() =
  doAssert newInternalWidget().captionLength() == 17
  doAssert releasedCount() == 0
  block:
    var original = newRenderer()
    let alias = original
    original = nil
    doAssert alias.enabled()
    alias.enabled = false
    doAssert not alias.enabled()
    doAssert releasedCount() == 0
  doAssert releasedCount() == 1
  block:
    var original = newNativeState()
    var copied = original
    renameState(copied, "copy")
    doAssert stateLabel(original) == "native"
    doAssert stateLabel(copied) == "copy"
    copied = copied
    copied = newNativeState()
    doAssert releasedCount() == 1
    var moved = move(original)
    doAssert stateLabel(original) == ""
    doAssert consumeState(moved) == "native"
    doAssert stateLabel(moved) == "native" # sink copies when used again
    doAssert releasedCount() == 1
  doAssert releasedCount() == 3
  doAssert consumeState(newNativeState()) == "native"
  doAssert releasedCount() == 4
  # Even one ref-sized managed field requires Nim's indirect result ABI.
  block:
    let original = newNativeLease()
    var copied = original
    copied = default(NativeLease)
    doAssert leaseLabel(original) == "lease"
    doAssert releasedCount() == 4
  doAssert releasedCount() == 5
  # A homogeneous float aggregate must retain its register-based ABI shape.
  let target = presentationTarget()
  doAssert targetArea(target) == 12
  let tableState = newNativeTableState()
  doAssert tableState.tableValue(1) == "one"
  var keys: seq[int8]
  for key in tableState.tableKeys:
    keys.add key
  doAssert keys == @[1'i8]

exercise()

var retainedState: NativeDrawingState

proc retainDrawingState(state: NativeDrawingState) =
  retainedState = state

block variantRef:
  let before = releasedCount()
  withDrawingState(retainDrawingState)
  doAssert not retainedState.isNil
  block:
    let alias = retainedState
    doAssert alias == retainedState
    retainedState = nil
    doAssert retainedState.isNil
    doAssert drawingStateLabel(alias) == "lease"
    doAssert releasedCount() == before
  doAssert releasedCount() == before + 1

block inheritedRef:
  let before = releasedCount()
  var owner: Widget
  block:
    var button = newButton("Run")
    owner = button
    doAssert widgetCaption(button) == "Run"
    doAssert buttonLeaseLabel(button) == "lease"
    button = default(Button)
  doAssert releasedCount() == before
  doAssert widgetCaption(owner) == "Run"
  owner = default(Widget)
  doAssert releasedCount() == before + 1
