## Registers source declarations and client code for a generated Nim module.

import std/macros

const
  nativeNimDeclarationPrefix* = "binnyNativeNimDeclaration"
  nativeNimDeclarationFormat* = "binny-native-nim-v1\n"

macro nativeNim*(binding_module: static[string], sections: untyped): untyped =
  ## Emits the `shared` section here and in the generated binding module.
  ## The optional `client` section precedes it in the generated module.
  ## Generation requires a matching path in the producer's `bindingModules`.
  sections.expectKind nnkStmtList
  var shared, client: NimNode
  for section in sections:
    section.expectKind {nnkCall, nnkCommand}
    section.expectLen 2
    section[1].expectKind nnkStmtList
    if section[0].eqIdent("shared") and shared.isNil:
      shared = section[1]
    elif section[0].eqIdent("client") and client.isNil:
      client = section[1]
    else:
      error("nativeNim accepts one shared section and one client section", section)
  result =
    if shared.isNil:
      newStmtList()
    else:
      shared.copyNimTree()
  when defined(binnyNativeDynlibProducer):
    var source = nativeNimDeclarationFormat & binding_module & "\n"
    if not client.isNil:
      source.add client.repr & "\n"
    if not shared.isNil:
      source.add shared.repr & "\n"
    let payload = newLit(source)
    let metadata = genSym(nskConst, nativeNimDeclarationPrefix)
    result.add quote do:
      const `metadata` {.used.} = `payload`
