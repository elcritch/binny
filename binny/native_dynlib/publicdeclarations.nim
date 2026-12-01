## Reads and selects source registrations using the compiler's public interfaces.
import std/[algorithm, os, sequtils, sets, strutils, tables]
import ./[artifacts, declarations, exportconfig, publictemplates, staticlib]
import ./nif/[bif, nifcore, nifqueries]

type
  PublicNativeDeclaration* = object
    symbol*, source*, body*: string
    dependencies*, typeSymbols*: seq[string]
    imports*: seq[string]
    routines*: seq[TemplateRoutine]
    ordinaryTemplate*: bool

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

  let compilerPaths = nativeCompilerSearchPaths(nimcacheDir)
  var registrations: OrderedTable[string, PublicNativeDeclaration]
  var sources: Table[string, SourceModule]
  var templates: OrderedTable[string, TemplateEvidence]
  let sourceSelectors = [("template", config.includeTemplates), ("iterator", config.includeIterators)]
  var matched = [newSeq[bool](config.includeTemplates.len),
    newSeq[bool](config.includeIterators.len)]
  for path in sorted(toSeq(activeSemanticBifPaths(nimcacheDir, sourcePath))):
    var module = loadNativeBif(path)
    let source = module.readModuleSource()
    let moduleName = path.splitFile.name.splitFile.name
    sources[moduleName] = (source, path)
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
    for name, visibility, declaration in module.declarations:
      if name.startsWith(publicNativeNimPrefix & "."):
        let registration = readRegistration(declaration, name)
        if registration.symbol in registrations and registrations[registration.symbol] != registration:
          fail("multiple client bodies registered for public native symbol " & registration.symbol)
        registrations[registration.symbol] = registration
      elif (config.includeTemplates.len > 0 or config.includeIterators.len > 0) and
          visibility == ivExported and name.semanticModule == moduleName and
          declaration.tagIs("sd"):
        let kind = declaration.sourceRoutineKind
        for category, (wantedKind, selectors) in sourceSelectors:
          if kind != wantedKind:
            continue
          var selected = false
          for index, selector in selectors:
            if selector.matchesNativeSource(source, sourceRoot, compilerPaths, name.semanticName) or
                selector.matchesNativeSource(declaration.lineInfoFile, sourceRoot, compilerPaths,
                  name.semanticName):
              matched[category][index] = true
              selected = true
          if selected:
            templates[name] = readTemplateEvidence(declaration, name, source, kind)
  for source in wanted.keys:
    fail("binding module was not imported by the producer: " & source)

  if config.requireMatches:
    for category, (kind, selectors) in sourceSelectors:
      for index, selector in selectors:
        if not matched[category][index]:
          fail("native " & kind & " inclusion matched no public " & kind & ": " &
            selector.source & " " & selector.name)
  var owners: Table[string, seq[int]]
  proc collectOwners(symbol: string) =
    let source = sources.getOrDefault(symbol.semanticModule).source
    for owner, iface in interfaces:
      if symbol notin iface:
        continue
      let facade = if config.bindingModules.len > 0: config.bindingModules[owner].path else: ""
      let excluded = config.excludeDeclarations.anyIt(
        (it.bindingModule.len == 0 or it.bindingModule.normalize == facade.normalize) and
        includeProc(it.name, it.source).matchesNativeSource(
          source, sourceRoot, compilerPaths, symbol.semanticName
        )
      )
      if not excluded:
        owners.mgetOrPut(symbol, @[]).add owner
  for symbol in registrations.keys:
    collectOwners(symbol)
  for symbol in templates.keys:
    collectOwners(symbol)

  let selectedTemplates = toSeq(templates.keys).toHashSet
  var projected: seq[PublicNativeProjection]
  var inProgress, visited: HashSet[string]
  proc visit(symbol: string) =
    if symbol in visited:
      return
    if symbol in inProgress:
      fail("cyclic public native declaration prerequisite: " & symbol)
    inProgress.incl symbol
    var declaration: PublicNativeDeclaration
    if symbol in templates:
      if symbol in registrations:
        fail("native template is also registered as a public declaration: " & symbol)
      let projection = renderProjectedTemplate(templates[symbol], sourceRoot,
        compilerPaths, config, sources, selectedTemplates)
      declaration = PublicNativeDeclaration(symbol: symbol, body: projection.body,
        dependencies: projection.dependencies, typeSymbols: projection.typeSymbols,
        imports: projection.imports, routines: projection.routines, ordinaryTemplate: true)
    elif symbol in registrations:
      declaration = registrations[symbol]
    else:
      fail("unregistered public native declaration prerequisite: " & symbol)
    declaration.source = sources.getOrDefault(symbol.semanticModule).source
    for dependency in declaration.dependencies:
      visit(dependency)
    inProgress.excl symbol
    visited.incl symbol
    projected.add PublicNativeProjection(declaration: declaration,
      owners: owners.getOrDefault(symbol))
  for symbol in registrations.keys:
    if symbol in owners:
      visit(symbol)
  for symbol in templates.keys:
    if symbol in owners:
      visit(symbol)
  result = projected
