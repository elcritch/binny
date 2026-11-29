## Registers source declarations and client code for a generated Nim module.

import std/[macrocache, macros]

const
  nativeNimDeclarationPrefix* = "binnyNativeNimDeclaration"
  nativeNimDeclarationFormat* = "binny-native-nim-v1\n"
  publicNativeNimPrefix* = "binnyPublicNativeNimDeclaration"
  registeredDeclarations = CacheTable"binny.nativeNim.registered.v1"

macro registerNativeNim*(symbol: typed, body: untyped): untyped =
  ## Lets a DSL attach client code to a symbol it defines. The producer's
  ## facade selects that symbol in a `nativeNim` project section.
  when defined(binnyNativeDynlibProducer):
    symbol.expectKind nnkSym
    registeredDeclarations[symbol.signatureHash] = newLit(body.repr)

macro emitPublicNativeNim(body: untyped, symbol: typed, requirements: varargs[typed]): untyped =
  when defined(binnyNativeDynlibProducer):
    symbol.expectKind nnkSym
    let metadata = genSym(nskTemplate, publicNativeNimPrefix)
    let dependencies = newNimNode(nnkTupleConstr)
    let types = newNimNode(nnkTupleConstr)
    proc addTypes(node: NimNode) =
      if node.kind == nnkSym:
        if node.symKind == nskType:
          types.add node
      else:
        for child in node:
          addTypes(child)
    for requirement in requirements:
      if requirement.typeKind == ntyTypeDesc:
        addTypes(requirement)
      else:
        requirement.expectKind nnkSym
        dependencies.add requirement
    let payload = newTree(nnkTupleConstr, symbol, newLit(body.repr & "\n"), dependencies, types)
    # The template body retains the bound symbol even for constants that would
    # otherwise fold to a literal in a typed expression.
    result = quote do:
      template `metadata`(): untyped {.used.} = `payload`

macro registerPublicNativeNim*(args: varargs[untyped]): untyped =
  ## Projects client code wherever the producer publicly exposes this symbol.
  ## Additional arguments name prerequisite declarations or types used by the
  ## body, which may also import independent modules available to consumers.
  when defined(binnyNativeDynlibProducer):
    if args.len < 2:
      error("registerPublicNativeNim expects a symbol and a declaration body", args)
    result = newCall(bindSym"emitPublicNativeNim", args[^1], args[0])
    for index in 1 ..< args.len - 1:
      result.add args[index]

macro emitNativeNim(bindingModule, client, shared: static[string],
                    symbols: varargs[typed]): untyped =
  var source = nativeNimDeclarationFormat & bindingModule & "\n" & client
  for symbol in symbols:
    symbol.expectKind nnkSym
    let key = symbol.signatureHash
    if key notin registeredDeclarations:
      error("no native client declaration registered for " & symbol.repr, symbol)
    source.add registeredDeclarations[key].strVal & "\n"
  source.add shared
  let payload = newLit(source)
  let metadata = genSym(nskConst, nativeNimDeclarationPrefix)
  result = quote do:
    const `metadata` {.used.} = `payload`

macro nativeNim*(args: varargs[untyped]): untyped =
  ## Emits `shared` locally and in the generated binding. In the client,
  ## `client` code and registered `project` symbols precede it. Omit the
  ## binding path in a facade listed in bindingModules.
  args.expectKind nnkArgList
  if args.len notin 1 .. 2:
    error("nativeNim expects sections and an optional binding module", args)
  let sections = args[^1]
  sections.expectKind nnkStmtList
  var shared, client, project: NimNode
  for section in sections:
    section.expectKind {nnkCall, nnkCommand}
    section.expectLen 2
    section[1].expectKind nnkStmtList
    if section[0].eqIdent("shared") and shared.isNil:
      shared = section[1]
    elif section[0].eqIdent("client") and client.isNil:
      client = section[1]
    elif section[0].eqIdent("project") and project.isNil:
      project = section[1]
    else:
      error("nativeNim accepts one shared, client, and project section each", section)
  result = if shared.isNil: newStmtList() else: shared.copyNimTree()
  when defined(binnyNativeDynlibProducer):
    let bindingModule = if args.len == 2: args[0] else: newLit("")
    let emit = newCall(bindSym"emitNativeNim", bindingModule,
      newLit(if client.isNil: "" else: client.repr & "\n"),
      newLit(if shared.isNil: "" else: shared.repr & "\n"))
    if not project.isNil:
      for symbol in project:
        emit.add symbol.copyNimTree()
    result.add emit
