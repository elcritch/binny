## Reconstruct selected source templates using their compiled declaration evidence.
import std/[algorithm, compilesettings, os, sets, strutils, tables]
import "$nim"/compiler/[ast, idents, llstream, options, parser, pathutils, renderer]
import ./[artifacts, exportconfig, staticlib]
import ./nif/[bif, nifcore, nifqueries]

type
  TemplateEvidence* = object
    symbol*, source*, file*, kind*: string
    line*, column*: int
    references*: seq[string]

  TemplateRoutine* = tuple[symbol, qualifier, fallbackImport: string]

  ProjectedTemplate* = object
    body*: string
    imports*, typeSymbols*, dependencies*: seq[string]
    routines*: seq[TemplateRoutine]

  SourceModule* = tuple[source, bifPath: string]

  BoundDeclaration = object
    kind, owner, typeSymbol: string
    exported: bool

  SourceImport = tuple[path, name: string]

proc fail(message: string) {.noinline, noreturn.} =
  raise newException(NativeArtifactError, message)

func semanticModule*(symbol: string): string =
  let last = symbol.rfind('.')
  if last >= 0: symbol[last + 1 .. ^1] else: ""

func semanticName*(symbol: string): string =
  let last = symbol.rfind('.')
  if last < 0:
    return symbol
  let index = symbol.rfind('.', last = last - 1)
  if index >= 0: symbol[0 ..< index] else: symbol[0 ..< last]

proc sourceRoutineKind*(declaration: Cursor): string =
  var children = declaration.childCursor()
  children.skip # Declared symbol.
  children.skip # Visibility.
  if children.tagIs("template") or children.tagIs("iterator"):
    result = children.tagName

proc boundReferences(node: Cursor, references: var HashSet[string]) =
  if node.cursorIsNil:
    return
  case node.kind
  of Symbol:
    references.incl node.symName
  of TagLit:
    if node.tagIs("td") or node.tagIs("sd") and node.findChildTag("param").cursorIsNil:
      # A first reference can carry the full definition. Its body does not
      # belong to the template being projected.
      let definition = node.findChildKind(SymbolDef)
      if not definition.cursorIsNil:
        references.incl definition.symName
    else:
      var child = node.childCursor()
      while child.hasMore:
        boundReferences(child, references)
        child.skip
  else:
    discard

proc readTemplateEvidence*(declaration: Cursor, symbol, source, kind: string): TemplateEvidence =
  let location = declaration.rawLineInfo
  result = TemplateEvidence(symbol: symbol, source: source, file: declaration.lineInfoFile, kind: kind,
    line: int(location.line), column: int(location.col))
  var references: HashSet[string]
  var child = declaration.childCursor()
  while child.hasMore:
    if child.tagIs(kind):
      boundReferences(child.findChildTag("stmts"), references)
      boundReferences(child.findChildTag("pragma"), references)
    elif child.tagIs("td"):
      boundReferences(child.findChildTag("formalparams"), references)
    child.skip
  references.excl symbol
  result.references = newSeqOfCap[string](references.len)
  for reference in references:
    result.references.add reference
  result.references.sort

proc parseFile(path: string): PNode =
  if path.len == 0 or not fileExists(path):
    fail("source file unavailable for a native template declaration: " & path)
  let configuration = newConfigRef()
  var parser: Parser
  parser.openParser(AbsoluteFile(path), llStreamOpen(readFile(path)), newIdentCache(), configuration)
  defer: parser.closeParser()
  result = parser.parseAll()
  if configuration.errorCounter != 0:
    fail("cannot parse native template source " & path)

proc nameNode(node: PNode): PNode =
  case node.kind
  of nkPostfix: nameNode(node[1])
  of nkPragmaExpr: nameNode(node[0])
  else: node

proc nameText(node: PNode): string =
  if node.kind == nkIdent:
    node.ident.s
  elif node.kind == nkAccQuoted:
    node.renderTree.strip(chars = {'`'})
  else:
    ""

proc findTemplate(node: PNode, evidence: TemplateEvidence): PNode =
  if (node.kind == nkTemplateDef and evidence.kind == "template") or
      (node.kind == nkIteratorDef and evidence.kind == "iterator"):
    let name = nameNode(node[0])
    if int(name.info.line) == evidence.line and int(name.info.col) == evidence.column and
        cmpIgnoreStyle(nameText(name), semanticName(evidence.symbol)) == 0:
      return node
  for child in node:
    let found = findTemplate(child, evidence)
    if found != nil:
      return found

proc importPath(node: PNode): string =
  case node.kind
  of nkStrLit, nkRStrLit, nkTripleStrLit:
    result = node.strVal
  else:
    result = node.renderTree.replace(" ", "")

proc addImport(node: PNode, imports: var seq[SourceImport], prefix = "") =
  if node.kind == nkImportAs and node.len == 2:
    imports.add (prefix & importPath(node[0]), nameText(node[1]))
    return
  if node.kind == nkInfix and node.len == 3:
    let op = nameText(node[0])
    if op == "as":
      imports.add (prefix & importPath(node[1]), nameText(node[2]))
      return
    if op == "/" and node[2].kind == nkBracket:
      for item in node[2]:
        addImport(item, imports, prefix & importPath(node[1]) & "/")
      return
  let path = prefix & importPath(node)
  imports.add (path, path.extractFilename.splitFile.name)

proc sourceImports(node: PNode, imports: var seq[SourceImport]) =
  case node.kind
  of nkImportStmt:
    for child in node: addImport(child, imports)
  of nkImportExceptStmt, nkFromStmt:
    if node.len > 0: addImport(node[0], imports)
  of nkStmtList, nkWhenStmt, nkElifBranch, nkElse:
    for child in node: sourceImports(child, imports)
  else:
    discard

proc usedQualifiers(node: PNode, qualifiers: var Table[string, seq[string]]) =
  if node.kind == nkDotExpr and node.len == 2:
    let base = nameText(node[0])
    let field = nameText(node[1])
    if base.len > 0 and field.len > 0 and base notin qualifiers.mgetOrPut(field.normalize, @[]):
      qualifiers[field.normalize].add base
  for child in node:
    usedQualifiers(child, qualifiers)

proc declarationEvidence(declaration: Cursor, exported: bool): BoundDeclaration =
  result.exported = exported
  var field = declaration.childCursor()
  var index = 0
  while field.hasMore and index <= 10:
    case index
    of 2:
      if field.kind == TagLit: result.kind = field.tagName
    of 9:
      if field.kind == Symbol:
        result.typeSymbol = field.symName
      elif field.tagIs("td"):
        let definition = field.findChildKind(SymbolDef)
        if not definition.cursorIsNil: result.typeSymbol = definition.symName
    of 10:
      if field.kind == Symbol:
        result.owner = field.symName
      elif field.tagIs("sd"):
        let definition = field.findChildKind(SymbolDef)
        if not definition.cursorIsNil: result.owner = definition.symName
    else: discard
    inc index
    field.skip

proc isModuleOwned(decl: BoundDeclaration, source: string): bool =
  decl.owner.len > 0 and decl.owner.semanticName == source.splitFile.name

proc addUnique[T](items: var seq[T], value: T) =
  if value notin items:
    items.add value

proc standardImport(source, libraryRoot: string): string =
  if libraryRoot.len > 0 and source.len > 0:
    let relative = relativePath(source, libraryRoot).replace('\\', '/')
    if not relative.isAbsolute and not relative.startsWith("../") and
        relative notin ["..", "system.nim"] and not relative.startsWith("system/"):
      let moduleName = source.splitFile.name
      result = "std/" & moduleName

proc sharedImport(source, sourceRoot, libraryRoot, name: string, isType: bool,
    compilerPaths: seq[string], config: NativeExportConfig): string =
  if isType:
    for item in config.typeImports:
      if (item.name == name or item.name == "*") and ((item.source.len > 0 and
          includeProc(name, item.source).matchesNativeSource(
            source, sourceRoot, compilerPaths, name)) or
          (item.source.len == 0 and source.splitFile.name == item.module.extractFilename)):
        return item.module
  else:
    for item in config.defaultImports:
      if (item.name == name or item.name == "*") and
          includeProc(name, item.source).matchesNativeSource(
          source, sourceRoot, compilerPaths, name):
        return item.module
  result = standardImport(source, libraryRoot)

proc usedPragma(node: PNode, name: string): bool =
  for pragma in node[pragmasPos]:
    if pragma.kind == nkIdent and cmpIgnoreStyle(pragma.ident.s, name) == 0:
      return true

proc templateFailure(evidence: TemplateEvidence, message: string) {.noreturn.} =
  fail("cannot project native " & evidence.kind & " " & evidence.symbol.semanticName & " at " &
    evidence.file & ":" & $evidence.line & ": " & message)

proc renderProjectedTemplate*(evidence: TemplateEvidence, sourceRoot: string,
    compilerPaths: seq[string], config: NativeExportConfig,
    modules: Table[string, SourceModule], selectedTemplates: HashSet[string]): ProjectedTemplate =
  let file = parseFile(evidence.file)
  let node = findTemplate(file, evidence)
  if node == nil:
    templateFailure(evidence, "no matching ordinary source declaration; rebuild the producer")
  if evidence.kind == "iterator" and usedPragma(node, "closure"):
    templateFailure(evidence, "only inline iterators can be projected as source")
  result.body = node.renderTree & "\n"

  var imports: seq[SourceImport]
  sourceImports(file, imports)
  if evidence.source != evidence.file:
    sourceImports(parseFile(evidence.source), imports)
  var qualifiers: Table[string, seq[string]]
  usedQualifiers(node, qualifiers)
  var libraryRoot: string
  for item in modules.values:
    if item.source.replace('\\', '/').endsWith("/lib/system.nim"):
      libraryRoot = item.source.parentDir
      break
  if libraryRoot.len == 0:
    libraryRoot = querySetting(SingleValueSetting.libPath)

  var moduleCache: Table[string, BifModule]
  proc lookup(symbol: string): BoundDeclaration =
    let id = symbol.semanticModule
    if id notin modules:
      return
    if id notin moduleCache:
      moduleCache[id] = loadNativeBif(modules[id].bifPath)
    for name, visibility, declaration in moduleCache[id].declarations:
      if name == symbol and declaration.tagIs("sd"):
        return declarationEvidence(declaration, visibility == ivExported)

  proc aliasFor(source, clientPath, name: string): string =
    for qualifier in qualifiers.getOrDefault(name.normalize):
      if source == evidence.source and cmpIgnoreStyle(qualifier, source.splitFile.name) == 0:
        return qualifier
      for item in imports:
        if cmpIgnoreStyle(item.name, qualifier) == 0:
          if item.path == clientPath:
            return qualifier
          let path = if item.path.endsWith(".nim"): item.path else: item.path & ".nim"
          for directory in @[evidence.source.parentDir, evidence.file.parentDir] & compilerPaths:
            let candidate = directory / path
            if fileExists(candidate) and expandFilename(candidate) == source:
              return qualifier
          let stdPath = standardImport(source, libraryRoot)
          if stdPath.len > 0 and item.path in [stdPath, stdPath.extractFilename]:
            return qualifier

  proc importLine(path, qualifier, name: string): string =
    if path.len > 0:
      result = "from " & path &
        (if qualifier.len > 0: " as " & nimIdentifier(qualifier) else: "") &
        " import " & nimIdentifier(name) & "\n"

  for symbol in evidence.references:
    let source = modules.getOrDefault(symbol.semanticModule).source
    let portableSource = source.replace('\\', '/')
    if source.len == 0 or (libraryRoot.len > 0 and
        (portableSource == (libraryRoot / "system.nim").replace('\\', '/') or
         portableSource.startsWith((libraryRoot / "system").replace('\\', '/') & "/"))):
      continue
    let name = symbol.semanticName
    if symbol.startsWith("`t"):
      # These references include resolved parameter/return types and do not
      # require a lexical module import unless the original source uses one.
      if standardImport(source, libraryRoot).len == 0:
        result.typeSymbols.addUnique symbol
      else:
        if symbol.semanticModule notin moduleCache:
          moduleCache[symbol.semanticModule] = loadNativeBif(modules[symbol.semanticModule].bifPath)
        for declarationName, visibility, declaration in moduleCache[symbol.semanticModule].declarations:
          if visibility == ivExported and declaration.tagIs("sd"):
            let evidence = declarationEvidence(declaration, true)
            if evidence.kind == "type" and evidence.typeSymbol == symbol:
              let path = standardImport(source, libraryRoot)
              let name = declarationName.semanticName
              result.imports.addUnique importLine(path, aliasFor(source, path, name), name)
              break
      continue
    let bound = lookup(symbol)
    let isType = bound.kind in ["type", "enumfield"]
    let importName = if bound.kind == "enumfield": bound.owner.semanticName else: name
    let clientPath = sharedImport(source, sourceRoot, libraryRoot, importName,
      isType, compilerPaths, config)
    let qualifier = aliasFor(source, clientPath, name)
    case bound.kind
    of "type", "enumfield":
      if standardImport(source, libraryRoot).len == 0:
        result.typeSymbols.addUnique (if bound.kind == "enumfield": bound.owner else: symbol)
      if qualifier.len > 0 and clientPath.len == 0:
        templateFailure(evidence, "cannot preserve qualifier " & qualifier & " for " & name &
          " without a shared type import")
    of "iterator", "template":
      if symbol in selectedTemplates:
        if qualifier.len > 0:
          templateFailure(evidence, "qualified projected source declaration " & name)
        result.dependencies.addUnique symbol
        continue
      if not bound.isModuleOwned(source):
        continue
    of "proc", "func", "method", "converter":
      if not bound.isModuleOwned(source):
        continue
      result.routines.addUnique((symbol, qualifier,
        if bound.exported: importLine(clientPath, qualifier, name) else: ""))
      continue
    of "macro", "const", "let", "var":
      if not bound.isModuleOwned(source):
        continue
    else:
      continue
    if clientPath.len > 0 and bound.exported:
      result.imports.addUnique importLine(clientPath, qualifier, name)
    elif bound.kind notin ["type", "enumfield"]:
      templateFailure(evidence, "unavailable producer symbol " & name & " from " & source)
