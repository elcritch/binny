## Anchors Nim type declarations to a shared source path for native libraries.

import std/macros

proc relocate(node: NimNode; file: string) =
  let info = node.lineInfoObj
  node.setLineInfo(file, info.line, info.column)
  for child in node:
    relocate(child, file)

macro binnyDeclaredIn*(file: static string; body: untyped): untyped =
  ## Nim includes the declaring file in the runtime identity compared by `of`.
  relocate(body, file)
  body

macro binnyNamedTypesDeclaredIn*(file: static string; names: static openArray[string];
    body: untyped): untyped =
  ## Changes only the named declarations in a mutually recursive type section.
  var remaining = @names
  for section in body:
    expectKind(section, nnkTypeSection)
    for declaration in section:
      var name = declaration[0]
      if name.kind == nnkPragmaExpr:
        name = name[0]
      if name.kind == nnkPostfix:
        name = name[1]
      let index = remaining.find(name.strVal)
      if index >= 0:
        relocate(declaration, file)
        remaining.delete(index)
  if remaining.len > 0:
    error("type declaration not found: " & remaining[0], body)
  body
