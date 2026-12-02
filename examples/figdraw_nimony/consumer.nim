import std/[assertions, syncio]
import figdraw_nimony

try:
  let
    tree = newTree()
    layer = 0'i8
    root = rectangle(0, 0, 200, 150)
    child = rectangle(10, 20, 40, 30)
    root_index = tree.addRoot(layer, root)
  assert int16(root_index) == 0
  assert tree.childCount(layer, root_index) == 0
  assert int16(tree.addChild(layer, root_index, child)) == 1
  assert tree.nodeCount(layer) == 2
  assert tree.childCount(layer, root_index) == 1
  echo "FigDraw render tree: 2 nodes, 1 child"
except ref BinnyError as error:
  echo error.msg
  quit 1
