## Reads and selects source registrations using the compiler's public interfaces.
import std/[algorithm, os, sequtils, sets, strutils, tables]
import ./[artifacts, declarations, exportconfig, staticlib]
import ./nif/[bif, nifcore, nifqueries]

type
  PublicNativeDeclaration* = object
    symbol*, source*, body*: string
    dependencies*, typeSymbols*: seq[string]

  PublicNativeProjection* = object
    declaration*: PublicNativeDeclaration
    ## Indices of the configured facades. Single-producer output uses index 0.
    ## Prerequisite declarations that are kept private have no owners.
    owners*: seq[int]

proc fail(message: string) {.noinline, noreturn.} =
  raise newException(NativeArtifactError, message)

proc referencedSymbol(node: Cursor): string =
  if node.cursorIsNil:
    return
  case node.kind
  of Symbol:
    result = node.symName
  of TagLit:
    case node.tagName
    of "sd":
      let definition = node.findChildKind(SymbolDef)
      if not definition.cursorIsNil:
        result = definition.symName
    of "nflags", "ht":
      var children = node.childCursor()
      while children.hasMore:
        let candidate = referencedSymbol(children)
        if candidate.len > 0 and not candidate.startsWith("`t"):
          result = candidate
        children.skip
    else:
      discard
  else:
    discard

proc tupleItems(tupleNode: Cursor): Cursor =
  if tupleNode.tagIs("tupleconstr"):
    result = tupleNode.childCursor()
    result.skip # Expression flags.
    result.skip # Expression type.

proc symbolList(node: Cursor): seq[string] =
  var items = tupleItems(node)
  while not items.cursorIsNil and items.hasMore:
    let symbol = referencedSymbol(items)
    if symbol.len == 0:
      fail("invalid symbol in a public native declaration registration")
    if symbol notin result:
      result.add symbol
    items.skip

proc readRegistration(declaration: Cursor, name: string): PublicNativeDeclaration =
  var fields = declaration.childCursor()
  while fields.hasMore:
    if fields.tagIs("template"):
      let body = fields.findChildTag("stmts")
      if not body.cursorIsNil:
        var items = tupleItems(body.findChildTag("tupleconstr"))
        if not items.cursorIsNil and items.hasMore:
          result.symbol = referencedSymbol(items)
          items.skip
          let text = items.findChildKind(StrLit)
          if result.symbol.len > 0 and not text.cursorIsNil:
            result.body = text.strVal
            items.skip
            result.dependencies = symbolList(items)
            items.skip
            result.typeSymbols = symbolList(items)
            return
    fields.skip
  fail("invalid public native declaration registration " & name)

proc selectedPublicNativeDeclarations*(nimcacheDir, sourceRoot, sourcePath: string,
    config: NativeExportConfig): seq[PublicNativeProjection] =
  ## Selects contracts from the exact compiled public interfaces. The output
  ## includes reachable prerequisites and lists each before its dependents.
  if sourcePath.len == 0:
    return
  var wanted: Table[string, seq[int]]
  var interfaces = newSeq[HashSet[string]](max(1, config.bindingModules.len))
  if config.bindingModules.len == 0:
    wanted[expandFilename(sourcePath)] = @[0]
  else:
    for owner, facade in config.bindingModules:
      for source in facade.sources:
        let path = expandFilename(sourceRoot / source)
        wanted.mgetOrPut(path, @[]).add owner

  var registrations: OrderedTable[string, PublicNativeDeclaration]
  var sources: Table[string, string]
  for path in sorted(toSeq(activeSemanticBifPaths(nimcacheDir, sourcePath))):
    var module = bif.load(path)
    let source = module.readModuleSource()
    let moduleName = path.splitFile.name.splitFile.name
    sources[moduleName] = source
    if source in wanted:
      var root = module.buf.beginRead()
      let interfaceNode = root.findChildTag("interface")
      if interfaceNode.cursorIsNil:
        fail("missing BIF interface for " & source)
      var member = interfaceNode.childCursor()
      while member.hasMore:
        if member.kind == Symbol:
          for owner in wanted[source]:
            interfaces[owner].incl member.symName
        member.skip
      root.endRead()
      wanted.del(source)
    for name, _, declaration in module.declarations:
      if name.startsWith(publicNativeNimPrefix & "."):
        let registration = readRegistration(declaration, name)
        if registration.symbol in registrations and registrations[registration.symbol] != registration:
          fail("multiple client bodies registered for public native symbol " & registration.symbol)
        registrations[registration.symbol] = registration
  for source in wanted.keys:
    fail("binding module was not imported by the producer: " & source)

  let compilerPaths = nativeCompilerSearchPaths(nimcacheDir)
  var owners: Table[string, seq[int]]
  for symbol, registration in registrations.mpairs:
    let parts = symbol.split('.')
    registration.source = sources.getOrDefault(parts[^1])
    for owner, iface in interfaces:
      if symbol notin iface:
        continue
      let facade = if config.bindingModules.len > 0: config.bindingModules[owner].path else: ""
      let excluded = config.excludeDeclarations.anyIt(
        (it.bindingModule.len == 0 or it.bindingModule.normalize == facade.normalize) and
        includeProc(it.name, it.source).matchesNativeSource(
          registration.source, sourceRoot, compilerPaths, parts[0]
        )
      )
      if not excluded:
        owners.mgetOrPut(symbol, @[]).add owner

  var projected: seq[PublicNativeProjection]
  var inProgress, visited: HashSet[string]
  proc visit(symbol: string) =
    if symbol in visited:
      return
    if symbol in inProgress:
      fail("cyclic public native declaration prerequisite: " & symbol)
    if symbol notin registrations:
      fail("unregistered public native declaration prerequisite: " & symbol)
    inProgress.incl symbol
    let declaration = registrations[symbol]
    for dependency in declaration.dependencies:
      visit(dependency)
    inProgress.excl symbol
    visited.incl symbol
    projected.add PublicNativeProjection(declaration: declaration,
      owners: owners.getOrDefault(symbol))
  for symbol in registrations.keys:
    if symbol in owners:
      visit(symbol)
  result = projected
