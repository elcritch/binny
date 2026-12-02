import binny/nimony_bindings
from figdraw import nil

const
  bindings {.strdefine.} = "figdraw_nimony.nim"
  library {.strdefine.} = "libfigdraw_nimony.so"

proc newTree(): figdraw.RenderFragments =
  figdraw.newRenderFragments()

proc rectangle(x, y, width, height: float32): figdraw.Fig =
  figdraw.Fig(kind: figdraw.nkRectangle, screenBox: figdraw.rect(x, y, width, height))

proc addRoot(tree: figdraw.RenderFragments; layer: figdraw.ZLevel;
    node: figdraw.Fig): figdraw.FigIdx =
  figdraw.addRoot(tree, layer, node)

proc addChild(tree: figdraw.RenderFragments; layer: figdraw.ZLevel;
    parent: figdraw.FigIdx; node: figdraw.Fig): figdraw.FigIdx =
  figdraw.addChild(tree, layer, parent, node)

proc nodeCount(tree: figdraw.RenderFragments; layer: figdraw.ZLevel): int =
  figdraw.len(tree, layer)

proc childCount(tree: figdraw.RenderFragments; layer: figdraw.ZLevel;
    parent: figdraw.FigIdx): int =
  figdraw.effectiveChildCount(tree, layer, parent)

generateNimonyBindings(
  bindings, library, "figdraw", newTree, rectangle, addRoot, addChild,
  nodeCount,
  childCount,
)
