## Builds a native Nim export surface from semantic BIF and compiler artifacts.
##
## This module matches public routine declarations from semantic BIF to compiler
## C artifacts, keeps the selected routines live across whole-program dead-code
## elimination, and promotes their Mach-O or ELF symbols after archiving.

import ../nimversion
import std/[algorithm, cmdline, json, options, os, osproc, sequtils, sets, sha1, streams, strutils, tables, tempfiles, times]
import nif/[bif, nifcore, nifcoreparse, nifqueries]
import nif/nifreader
import cachepaths
import exportconfig
import genericexports
from model import nativeTypeInfoDeclarations, rootRefAbiExpression

export cachepaths

type
  NativeStaticLibError* = object of CatchableError

  NativeCodegenBackend* = enum
    ncbC
    ncbIncremental

  NativeExportSymbol* = object
    sourcePath*: string
    nifSymbol*: string
    ## Methods use their dispatcher for calls, while retaining the source
    ## declaration for ABI signature reconstruction and export selection.
    backendNifSymbol*: string
    cSymbol*: string
    mayRaise*: bool
    iteratorRoutine*: bool
    borrowedRoutine*: bool ## Recreated in the consumer; has no native entry point.
    inlineRoutine: bool
    sourceLine, sourceColumn: int
    expansionLine, expansionColumn: int
    expansionFile, declarationFile: string
    matchParameterTypes: bool
    overloadParameters: seq[string]
    genericArguments: seq[string]
    genericSources: seq[string]
    genericOrigin*: string
    genericArgumentSelectors: seq[string]
    genericCompilerArgumentSelectors: seq[string]
    genericSignature: string

  NativeHookSymbol* = object
    sourcePath*: string
    typeSymbol*: string
    typeName*: string
    hookKind*: string
    nifSymbol*: string
    cSymbol*: string
    forbidden*: bool

  NativeOpaqueExport* = object
    sourcePath*, typeName*, nifSymbol*, hookPrefix*: string
    rootRef*, finalRef*: bool
    subclassable*: bool
    ## Consumers receive a generated stand-in declaration, not the source module.
    standIn*: bool
    inferred*: bool ## Selected by Binny for a public descendant.
    ## Exported fields declared by the type itself, in declaration order.
    fieldNames*: seq[string]
    ## Own fields with a default value. The value is
    ## ``standInDefaultCandidate`` for an exported top-level field, whose
    ## expression the stand-in may reproduce, and "" otherwise.
    fieldDefaults*: seq[tuple[name, value: string]]

  CDefinition = object
    nifSymbol: string
    cSymbol: string
    flags: string

  ParameterMatcher = proc(symbol: string, types: seq[string]): bool

const
  routineKinds = ["proc", "func", "method", "converter", "iterator"]
  hookKinds = ["=destroy", "=copy", "=dup", "=sink", "=trace", "=wasMoved"]
  machMagic64 = 0xfeedfacf'u32
  loadCommandSymtab = 0x2'u32
  machHeader64Size = 32
  nlist64Size = 16
  nTypeExternal = 0x01'u8
  nTypeMask = 0x0e'u8
  nTypeUndefined = 0x00'u8
  nTypePrivateExternal = 0x10'u8
  elfClass64 = 2'u8
  elfDataLittleEndian = 1'u8
  elfHeader64Size = 64
  elfSectionHeader64Size = 64
  elfSymbol64Size = 24
  elfSectionSymbolTable = 2'u32
  elfSectionDynamicSymbols = 11'u32
  elfUndefinedSection = 0'u16
  elfBindingGlobal = 1'u8
  elfBindingWeak = 2'u8
  elfVisibilityMask = 0x03'u8
  exceptionBridgeStateKey = "$exceptionBridge"
  nativeCompilerPathsFilename* = "binny_nim_paths.json"
  nativePackageSelectorPrefix* = "$pkg/"

proc fail(message: string) {.noreturn.} =
  raise newException(NativeStaticLibError, message)

const standInDefaultCandidate* = "exported"

func semanticModule(symbol: string): string =
  let separator = symbol.rfind('.')
  if separator >= 0:
    result = symbol[separator + 1 ..^ 1]

func semanticName(symbol: string): string =
  let moduleSeparator = symbol.rfind('.')
  if moduleSeparator < 0:
    return symbol
  let qualifiedName = symbol[0 ..< moduleSeparator]
  let overloadSeparator = qualifiedName.rfind('.')
  if overloadSeparator < 0:
    result = qualifiedName
  else:
    result = qualifiedName[0 ..< overloadSeparator]

func semanticOverload(symbol: string): string =
  let moduleSeparator = symbol.rfind('.')
  if moduleSeparator < 0:
    return
  let
    qualifiedName = symbol[0 ..< moduleSeparator]
    overloadSeparator = qualifiedName.rfind('.')
  if overloadSeparator >= 0:
    result = qualifiedName[overloadSeparator + 1 ..^ 1]

func mangleCName(value: string): string =
  var requiresUnderscore = false
  for index, character in value:
    template special(replacement: string) =
      result.add replacement
      requiresUnderscore = true

    case character
    of 'a' .. 'z', 'A' .. 'Z', '0' .. '9':
      if index == 0 and character in {'0' .. '9'}:
        result.add 'X'
      result.add character
    of '_':
      if index == 0 or index == value.high or value[index + 1] notin {'0' .. '9'}:
        result.add character
    of '$':
      special("dollar")
    of '%':
      special("percent")
    of '&':
      special("amp")
    of '^':
      special("roof")
    of '!':
      special("emark")
    of '?':
      special("qmark")
    of '*':
      special("star")
    of '+':
      special("plus")
    of '-':
      special("minus")
    of '/':
      special("slash")
    of '\\':
      special("backslash")
    of '=':
      special("eq")
    of '<':
      special("lt")
    of '>':
      special("gt")
    of '~':
      special("tilde")
    of ':':
      special("colon")
    of '.':
      special("dot")
    of '@':
      special("at")
    of '|':
      special("bar")
    else:
      result.add 'X'
      result.add toHex(ord(character), 2)
      requiresUnderscore = true
  if requiresUnderscore:
    result.add '_'

func cSymbolPrefix(symbol: string): string =
  let overload = symbol.semanticOverload
  if overload.len > 0:
    result = symbol.semanticName.mangleCName & "_u" & overload & "__"

func bifModuleSuffix(path: string): string =
  let name = path.extractFilename
  const suffix = ".s.bif"
  if name.endsWith(suffix):
    result = name[0 ..< name.len - suffix.len]

proc normalizedAbsolutePath(path: string): string =
  if fileExists(path) or dirExists(path):
    result = expandFilename(path)
  else:
    result = absolutePath(path)
  normalizePath(result)

proc pathIsWithin(path, root: string): bool =
  let relative = relativePath(path, root)
  result =
    not relative.isAbsolute and relative != ".." and
    not relative.startsWith(".." & $DirSep)

proc nativeCompilerSearchPaths*(nimcacheDir: string): seq[string] =
  ## Returns the compiler import roots captured by the native-dynlib builder.
  let path = nimcacheDir / nativeCompilerPathsFilename
  if not fileExists(path):
    return
  let description = parseFile(path)
  if description.kind != JObject or not description.hasKey("lib_paths") or
      description["lib_paths"].kind != JArray:
    fail("invalid native compiler path manifest: " & path)
  for node in description["lib_paths"]:
    if node.kind != JString:
      fail("invalid native compiler path in " & path)
    let searchPath = normalizedAbsolutePath(node.getStr)
    if searchPath notin result:
      result.add searchPath

proc computeSourceSelectorPaths(
    sourcePath, sourceRoot: string, compilerPaths: openArray[string]
): seq[string] =
  let
    source = normalizedAbsolutePath(sourcePath)
    root = normalizedAbsolutePath(sourceRoot)
  result.add relativePath(source, root).replace('\\', '/')
  for compilerPath in compilerPaths:
    if pathIsWithin(source, compilerPath):
      let candidate = relativePath(source, compilerPath).replace('\\', '/')
      if candidate notin result:
        result.add candidate

type SourceSelectorCache = object
  ## Selector paths for one source root and compiler search-path list.
  sourceRoot: string
  compilerPaths: seq[string]
  paths: Table[string, seq[string]]

var sourceSelectorCache {.threadvar.}: SourceSelectorCache

proc sameSearchPaths(cached: seq[string], paths: openArray[string]): bool =
  if cached.len != paths.len:
    return false
  for index, path in paths:
    if cached[index] != path:
      return false
  true

proc sourceSelectorPaths(
    sourcePath, sourceRoot: string, compilerPaths: openArray[string]
): seq[string] =
  ## Export selection asks for the same few hundred sources once per routine,
  ## type and selector; each answer normalizes the path against every compiler
  ## search path. Reuse answers while the root and search paths are unchanged.
  if sourceSelectorCache.sourceRoot != sourceRoot or
      not sourceSelectorCache.compilerPaths.sameSearchPaths(compilerPaths):
    sourceSelectorCache = SourceSelectorCache(
      sourceRoot: sourceRoot, compilerPaths: @compilerPaths
    )
  sourceSelectorCache.paths.withValue(sourcePath, cached):
    return cached[]
  result = computeSourceSelectorPaths(sourcePath, sourceRoot, compilerPaths)
  sourceSelectorCache.paths[sourcePath] = result

proc nativeSourceSelectorPaths*(
    nimcacheDir, sourceRoot, sourcePath: string
): seq[string] =
  ## Returns legacy source-root and compiler-import-relative selector paths.
  result = sourceSelectorPaths(
    sourcePath, sourceRoot, nativeCompilerSearchPaths(nimcacheDir)
  )
  for index in 1 ..< result.len:
    result[index] = nativePackageSelectorPrefix & result[index]

proc matchesNativeSourcePaths(
    selector: NativeProcSelector, candidates: openArray[string], name: string
): bool =
  if selector.source.startsWith(nativePackageSelectorPrefix):
    var packageSelector = selector
    packageSelector.source = selector.source[nativePackageSelectorPrefix.len ..^ 1]
    for index in 1 ..< candidates.len:
      if packageSelector.matches(candidates[index], name):
        return true
  elif candidates.len > 0:
    result = selector.matches(candidates[0], name)

proc matchesNativeSource*(
    selector: NativeProcSelector, sourcePath, sourceRoot: string,
    compilerPaths: openArray[string], name: string,
): bool =
  if sourcePath.len == 0:
    return false
  result = selector.matchesNativeSourcePaths(
    sourceSelectorPaths(sourcePath, sourceRoot, compilerPaths), name
  )

proc selectedOnlyByNamePattern(
    routine: NativeExportSymbol, sourceRoot: string, compilerPaths: openArray[string],
    exportConfig: NativeExportConfig,
    matchesParameters: ParameterMatcher,
): bool =
  ## Whether ``includeProcs`` selects the routine only through name globs.
  let
    candidates = sourceSelectorPaths(routine.sourcePath, sourceRoot, compilerPaths)
    name = semanticName(routine.nifSymbol)
  for selector in exportConfig.includeProcs:
    if selector.matchesNativeSourcePaths(candidates, name) and
        (selector.typeArgs.len == 0 or routine.genericArgumentSelectors.len == 0 or
         selector.typeArgs == routine.genericArgumentSelectors or
         selector.typeArgs == routine.genericCompilerArgumentSelectors) and
        (selector.paramTypes.isNone or
         matchesParameters(routine.nifSymbol, selector.paramTypes.get)):
      if '*' notin selector.name or selector.typeArgs.len > 0 or
          selector.paramTypes.isSome:
        return false
      result = true

proc compilerRelativeSourcePath(
    sourcePath, sourceRoot: string, compilerPaths: openArray[string]
): string =
  let candidates = sourceSelectorPaths(sourcePath, sourceRoot, compilerPaths)
  if candidates.len > 1:
    result = nativePackageSelectorPrefix & candidates[1]
  elif candidates.len > 0:
    result = candidates[0]

proc readModuleSource*(module: var BifModule): string =
  var cursor = module.buf.beginRead()
  let sourceNode = cursor.findDescendantTag("modulesrc")
  let source = sourceNode.findChildKind(StrLit)
  if not source.cursorIsNil:
    result = source.strVal
  cursor.endRead()

proc incrementalSemanticDir(nimcacheDir, backendDir: string): string =
  ## The IC driver keys its semantic cache by the active build arguments.
  let colocated = backendDir.parentDir.parentDir.parentDir / "sem"
  if dirExists(colocated):
    return colocated
  let stamp = nimcacheDir / "ic_build_args.txt"
  if fileExists(stamp):
    let signature = $secureHash(readFile(stamp))
    let configured = nimcacheDir / "configs" / signature / "sem"
    if dirExists(configured):
      return configured
  result = colocated

type IncrementalProgram = object
  stamp: (Time, BiggestInt)
  modules: HashSet[string]

var incrementalPrograms {.threadvar.}: Table[string, IncrementalProgram]

proc incrementalProgramModules(sem, mainSuffix: string): Option[HashSet[string]] =
  ## Names the semantic BIFs of the program IC last built for ``mainSuffix``.
  ## IC's shared cache keeps modules that this program no longer imports.
  let buildFile = sem / (mainSuffix & ".frontend.build.nif")
  if not fileExists(buildFile):
    return
  let stamp = (getLastModificationTime(buildFile), getFileSize(buildFile))
  incrementalPrograms.withValue(buildFile, cached):
    if cached.stamp == stamp:
      return some(cached.modules)
  var modules: HashSet[string]
  var reader = nifreader.open(buildFile)
  defer: reader.close()
  var token: ExpandedToken
  while true:
    reader.next(token)
    if token.tk == EofToken:
      break
    if token.tk == StringLit:
      let path = reader.decodeStr(token).replace('\\', '/')
      if path.endsWith(".s.bif"):
        modules.incl path.split('/')[^1]
  incrementalPrograms[buildFile] = IncrementalProgram(stamp: stamp, modules: modules)
  result = some(modules)

iterator semanticBifPaths*(nimcacheDir: string): string =
  var backendDir = incrementalBackendDir(nimcacheDir)
  if backendDir != nimcacheDir:
    var sem: string
    let stamp = readFile(nimcacheDir / "ic_link_args.txt").splitLines()
    let statePath = nimcacheDir / "binny_native_build.json"
    if stamp.len >= 2 and fileExists(statePath):
      let state = parseFile(statePath)
      if normalizedAbsolutePath(stamp[1]) == state.getOrDefault("rootSource").getStr:
        # The generated entry point can move generic instances to other BIFs.
        # Keep the producer's semantic view and resolve it against the new C.
        backendDir = state["semanticBackendDir"].getStr
        sem = state.getOrDefault("semanticDir").getStr
    if sem.len == 0:
      sem = incrementalSemanticDir(nimcacheDir, backendDir)
    let
      mainSuffix = backendDir.extractFilename
      main = sem / "main" / mainSuffix
      program = incrementalProgramModules(sem, mainSuffix)
      modules = program.get(initHashSet[string]())
    for path in walkFiles(main / "*.s.bif"):
      yield path
    for path in walkFiles(sem / "*.s.bif"):
      let name = path.extractFilename
      if not fileExists(main / name) and (program.isNone or name in modules):
        yield path
  else:
    for path in walkFiles(nimcacheDir / "*.s.bif"):
      yield path

proc loadNativeBif*(path: string): BifModule =
  ## Native binding generation revisits metadata across several passes.
  ## Use owned tokens so completed passes release their buffers and pools.
  bif.loadOwned(path)

proc findSemanticBifPath*(nimcacheDir, sourcePath: string): string =
  ## Finds the semantic BIF whose module source matches ``sourcePath``.
  let expected = normalizedAbsolutePath(sourcePath)
  for path in semanticBifPaths(nimcacheDir):
    var module = loadNativeBif(path)
    let candidate = module.readModuleSource()
    if candidate.len > 0 and normalizedAbsolutePath(candidate) == expected:
      return path
  fail("semantic BIF not found for: " & sourcePath)

func libraryStem(path: string): string =
  let name = path.extractFilename
  for marker in [".dylib", ".so", ".dll"]:
    let position = name.find(marker)
    if position > 0 and (
      position + marker.len == name.len or
      marker == ".so" and name[position + marker.len] == '.'
    ):
      return name[0 ..< position]
  result = name.splitFile.name
  if result.len == 0:
    result = name

func symbolFragment(value: string): string =
  var previousWasUnderscore = false
  for character in value:
    if character in {'A' .. 'Z', 'a' .. 'z', '0' .. '9'}:
      result.add character
      previousWasUnderscore = false
    elif not previousWasUnderscore:
      result.add '_'
      previousWasUnderscore = true
  while result.len > 0 and result[^1] == '_':
    result.setLen(result.len - 1)
  if result.len == 0:
    result = "library"
  elif result[0] in {'0' .. '9'}:
    result = "lib_" & result

proc nativeInitSymbol*(libraryName, bifPath: string): string =
  ## Returns the exported alias used to initialize one native Nim library.
  let identity = bifModuleSuffix(bifPath)
  if identity.len == 0:
    fail("semantic BIF has an invalid filename: " & bifPath)
  result =
    libraryStem(libraryName).symbolFragment & "_NimMain_" & identity.symbolFragment

proc isRoutineDeclaration(declaration: Cursor): bool =
  if declaration.kind != TagLit:
    return false
  var children = declaration.childCursor()
  while children.hasMore:
    if children.kind == TagLit and children.tagName in routineKinds:
      var marker = children.childCursor()
      if not marker.hasMore:
        result = true
      elif not children.findChildTag("genericparams").cursorIsNil:
        # Generic declarations have no runtime symbol until instantiated.
        return false
    children.skip

proc isSourceRoutineDeclaration(declaration: Cursor): bool =
  if not declaration.isRoutineDeclaration:
    return false
  var children = declaration.childCursor()
  while children.hasMore:
    if children.kind == TagLit and children.tagName in routineKinds and
        not children.findChildTag("ht").cursorIsNil:
      return true
    children.skip

proc methodDispatcherSymbol(declaration: Cursor): string =
  var children = declaration.childCursor()
  while children.hasMore:
    if children.kind == TagLit and children.tagName == "method" and
        not children.findChildTag("ht").cursorIsNil:
      var parts = children.childCursor()
      while parts.hasMore:
        if parts.kind == TagLit and parts.tagName == "sd" and
            not parts.findChildTag("method").cursorIsNil:
          let name = parts.findChildKind(SymbolDef)
          if not name.cursorIsNil:
            return name.symName
        parts.skip
      # Overrides refer to the existing dispatcher instead of defining it.
      let dispatcher = children.findLastChildKind(Symbol)
      if not dispatcher.cursorIsNil:
        return dispatcher.symName
    children.skip

func backendSymbol(symbol: NativeExportSymbol): string =
  if symbol.backendNifSymbol.len > 0:
    symbol.backendNifSymbol
  else:
    symbol.nifSymbol

func thunkKey(symbol: NativeExportSymbol): string =
  if symbol.genericOrigin.len > 0:
    "generic:" & symbol.genericOrigin & "\x1f" & symbol.genericArgumentSelectors.join("\x1f")
  else:
    symbol.nifSymbol

proc declarationTypeSymbol(declaration: Cursor): string =
  let typeDesc = declaration.findChildTag("td")
  if not typeDesc.cursorIsNil:
    let typeId = typeDesc.findChildKind(SymbolDef)
    if not typeId.cursorIsNil:
      result = typeId.symName

func symbolBase(symbol: string): string =
  let separator = symbol.find('.')
  if separator < 0:
    result = symbol
  else:
    result = symbol[0 ..< separator]

proc hasDescendantIdent(node: Cursor, name: string): bool =
  if node.kind != TagLit:
    return false
  var children = node.childCursor()
  while children.hasMore:
    if children.kind == Ident and children.strVal == name:
      return true
    if children.kind == TagLit and children.hasDescendantIdent(name):
      return true
    children.skip

proc firstParameterType(declaration: Cursor): string =
  let formals = declaration.findDescendantTag("formalparams")
  if formals.cursorIsNil:
    return
  var children = formals.childCursor()
  while children.hasMore:
    if children.kind == TagLit and children.tagName == "sd" and
        not children.findChildTag("param").cursorIsNil:
      let typeDesc = children.findChildTag("td")
      if not typeDesc.cursorIsNil:
        let typeId = typeDesc.findChildKind(SymbolDef)
        if not typeId.cursorIsNil:
          result = typeId.symName
          if result.startsWith("`t23."):
            let element = typeDesc.lastCompilerTypeSon
            if element.len > 0:
              result = element
          return
      let typeSymbol = children.findChildKind(Symbol)
      if not typeSymbol.cursorIsNil:
        return typeSymbol.symName
    children.skip

proc activeSemanticModules(nimcacheDir, mainSource: string): HashSet[string] =
  if mainSource.len == 0: return
  var paths: Table[string, string]
  for path in semanticBifPaths(nimcacheDir):
    paths[bifModuleSuffix(path)] = path
  var pending = @[bifModuleSuffix(findSemanticBifPath(nimcacheDir, mainSource))]
  while pending.len > 0:
    let identity = pending.pop()
    if identity in result: continue
    result.incl identity
    var module = loadNativeBif(paths[identity])
    var root = module.buf.beginRead()
    var child = root.childCursor()
    while child.hasMore:
      if child.tagIs("import"):
        let imported = child.findChildKind(StrLit)
        if not imported.cursorIsNil: pending.add imported.strVal
      child.skip
    root.endRead()

iterator activeSemanticBifPaths*(nimcacheDir, mainSource: string): string =
  let active = activeSemanticModules(nimcacheDir, mainSource)
  for path in semanticBifPaths(nimcacheDir):
    if bifModuleSuffix(path) in active:
      yield path

func hasSubclassableTypes(config: NativeExportConfig): bool =
  for item in config.typeImports:
    if item.subclassable: return true

proc sharedRootConfig*(config: NativeExportConfig): NativeExportConfig =
  ## Selects the source-owned declarations that supply shared reference ABI probes.
  for item in config.typeImports:
    if item.subclassable:
      result.opaqueTypes.add opaqueType(item.name, item.source)

proc refObjectBody(declaration: Cursor): Cursor =
  ## The ``object`` body of a ``ref object`` source declaration, or nil.
  let source = declaration.findChildTag("type0")
  if source.cursorIsNil: return
  let refType = source.findChildTag("refty")
  if refType.cursorIsNil: return
  result = refType.findChildTag("objectty")

proc refObjectBase(declaration: Cursor): string =
  ## The symbol a ``ref object of Base`` declaration inherits, or "".
  let body = declaration.refObjectBody
  if body.cursorIsNil: return
  let inherit = body.findChildTag("ofinherit")
  if inherit.cursorIsNil: return
  let base = inherit.findChildKind(Symbol)
  if not base.cursorIsNil:
    result = base.symName

proc fieldNameNode(node: Cursor): tuple[name: string, exported: bool] =
  ## Reads ``name``, ``name*`` or either with pragmas from a field definition.
  var target = node
  if target.tagIs("pragmax") or target.tagIs("pragmaexpr"):
    var child = target.childCursor()
    while child.hasMore and child.kind != TagLit:
      child.skip
    if not child.hasMore: return
    target = child
  if target.tagIs("ident"):
    let ident = target.findChildKind(Ident)
    if not ident.cursorIsNil: result.name = ident.strVal
  elif target.tagIs("postfix"):
    result.exported = true
    var child = target.childCursor()
    while child.hasMore:
      if child.tagIs("ident"):
        let ident = child.findChildKind(Ident)
        if not ident.cursorIsNil and ident.strVal != "*":
          result.name = ident.strVal
      child.skip

iterator ownFields*(declaration: Cursor): tuple[name: string, exported: bool, default: Cursor] =
  ## Top-level fields of a ``ref object`` declaration with their default node.
  ## Fields in ``case`` and ``when`` sections are not visited.
  let body = declaration.refObjectBody
  if not body.cursorIsNil:
    let records = body.findChildTag("reclist")
    if not records.cursorIsNil:
      var definition = records.childCursor()
      while definition.hasMore:
        if definition.tagIs("identdefs"):
          var parts: seq[Cursor]
          var child = definition.childCursor()
          while child.hasMore:
            parts.add child
            child.skip
          # (identdefs . . names... type default)
          if parts.len >= 4:
            for index in 2 ..< parts.len - 2:
              let field = fieldNameNode(parts[index])
              if field.name.len > 0:
                yield (field.name, field.exported, parts[^1])
        definition.skip

proc exportedFieldNames(declaration: Cursor): seq[string] =
  ## Exported top-level fields of a ``ref object`` declaration.
  for field in declaration.ownFields:
    if field.exported and field.name.allIt(it in IdentChars):
      result.add field.name

proc collectDefaults(node: Cursor, conditional: bool,
    result: var seq[tuple[name, value: string]]) =
  ## Records field defaults. Fields in an active ``when`` branch or a ``case``
  ## section are padding in a stand-in, so their defaults are unreproducible.
  if node.kind != TagLit: return
  case node.tagName
  of "identdefs":
    var parts: seq[Cursor]
    var child = node.childCursor()
    while child.hasMore:
      parts.add child
      child.skip
    if parts.len >= 4 and not parts[^1].tagIs("empty"):
      for index in 2 ..< parts.len - 2:
        let field = fieldNameNode(parts[index])
        if field.name.len > 0:
          # The binding reader parses reproducible candidates' expressions.
          result.add (field.name,
            if field.exported and not conditional: standInDefaultCandidate else: "")
  of "recwhen":
    # Conditions arrive folded to `true` or `false`; only one branch exists
    # in the layout. An unfolded condition keeps every remaining branch.
    var branch = node.childCursor()
    while branch.hasMore:
      if branch.tagIs("elif"):
        var condition: Cursor
        var records: Cursor
        var child = branch.childCursor()
        var index = 0
        while child.hasMore:
          if index == 2: condition = child
          if child.tagIs("reclist"): records = child
          inc index
          child.skip
        let decided = not condition.cursorIsNil and condition.kind == Symbol and
          condition.symName.semanticName in ["true", "false"]
        let active = not decided or condition.symName.semanticName == "true"
        if active and not records.cursorIsNil:
          collectDefaults(records, true, result)
        if decided and active: return
      elif branch.tagIs("else"):
        let records = branch.findChildTag("reclist")
        if not records.cursorIsNil:
          collectDefaults(records, true, result)
      branch.skip
  of "reclist", "reccase", "of", "else", "elif":
    let nested = conditional or node.tagName != "reclist"
    var child = node.childCursor()
    while child.hasMore:
      collectDefaults(child, nested, result)
      child.skip
  else:
    discard

proc fieldDefaults(declaration: Cursor): seq[tuple[name, value: string]] =
  let body = declaration.refObjectBody
  if body.cursorIsNil: return
  let records = body.findChildTag("reclist")
  if not records.cursorIsNil:
    collectDefaults(records, false, result)

proc aliasTarget(declaration: Cursor): string =
  ## The type a plain ``Alias = Target`` declaration names, or "".
  let source = declaration.findChildTag("type0")
  if source.cursorIsNil: return
  let body = source.findChildTag("ht")
  if body.cursorIsNil: return
  # (ht <compiler type id> <declared symbol>)
  let target = body.findLastChildKind(Symbol)
  if not target.cursorIsNil: result = target.symName

proc resolveAlias(symbol: string, aliases: Table[string, string]): string =
  var seen: HashSet[string]
  result = symbol
  while result in aliases and result notin seen:
    seen.incl result
    result = aliases[result]

proc collectTypeUses(node: Cursor, typeOwners: Table[string, string],
    used: var HashSet[string], pending: var seq[string]) =
  case node.kind
  of Symbol, SymbolDef:
    let owner = typeOwners.getOrDefault(node.symName)
    if owner.len > 0 and owner notin used:
      used.incl owner
      pending.add owner
  of TagLit:
    var child = node.childCursor()
    while child.hasMore:
      collectTypeUses(child, typeOwners, used, pending)
      child.skip
  else:
    discard

proc usedSourceTypes(modules: var seq[BifModule], declarations: Table[string, Cursor],
    typeOwners: Table[string, string], configured: HashSet[string]): HashSet[string] =
  ## Follow references from producer code and explicitly selected types. The
  ## interface lists and standalone type declarations include unused classes.
  result = configured
  var pending = toSeq(configured.items)
  for module in modules.mitems:
    var root = module.buf.beginRead()
    var node = root.childCursor()
    var inImplementation = false
    while node.hasMore:
      if node.tagIs("implementation"):
        inImplementation = true
      elif inImplementation and not node.tagIs("type"):
        collectTypeUses(node, typeOwners, result, pending)
      node.skip
    root.endRead()
  while pending.len > 0:
    let symbol = pending.pop()
    if symbol in declarations:
      collectTypeUses(declarations[symbol], typeOwners, result, pending)

proc inferNativeTypes*(
    config: NativeExportConfig, nimcacheDir, sourceRoot, mainSource: string
): tuple[config: NativeExportConfig, unused: HashSet[string]] =
  ## Adds public producer descendants of stand-in and opaque bases. A
  ## descendant of a stand-in becomes a stand-in unless its module also
  ## supplies other imported records, which a replacement module would hide;
  ## it is then an opaque reference, like a descendant of an opaque type.
  ## Explicit type imports and opaque types keep their configured treatment.
  result.config = config
  if not config.typeImports.anyIt(it.standIn) and config.opaqueTypes.len == 0: return
  let active = activeSemanticModules(nimcacheDir, mainSource)
  let compilerPaths = nativeCompilerSearchPaths(nimcacheDir)
  type Candidate = tuple[symbol, name, base, source, module: string, privateBase: bool]
  var candidates: seq[Candidate]
  var standIns, opaques, configured, retainedModules: HashSet[string]
  var aliases, privateBases, typeOwners: Table[string, string]
  var declarations: Table[string, Cursor]
  var modules: seq[BifModule]
  for path in semanticBifPaths(nimcacheDir):
    let identity = bifModuleSuffix(path)
    if active.len > 0 and identity notin active:
      continue
    var module = loadNativeBif(path)
    let source = module.readModuleSource().normalizedAbsolutePath
    let sourcePaths = sourceSelectorPaths(source, sourceRoot, compilerPaths)
    for symbol, visibility, declaration in module.declarations:
      if semanticModule(symbol) != identity or
          declaration.findChildTag("type").cursorIsNil:
        continue
      let target = declaration.aliasTarget
      if target.len > 0:
        aliases[symbol] = target
      declarations[symbol] = declaration
      typeOwners[symbol] = symbol
      let typeId = declaration.declarationTypeSymbol
      if typeId.len > 0:
        discard typeOwners.mgetOrPut(typeId, symbol)
      let base = declaration.refObjectBase
      if visibility != ivExported:
        if base.len > 0:
          privateBases[symbol] = base
        continue
      let name = symbol.semanticName
      let sourceType = declaration.findChildTag("type0")
      for item in config.typeImports:
        if includeProc(item.name, item.source).matchesNativeSourcePaths(sourcePaths, name):
          configured.incl symbol
          if item.standIn:
            standIns.incl symbol
          elif sourceType.cursorIsNil or sourceType.findChildTag("enumty").cursorIsNil:
            retainedModules.incl identity
      for item in config.opaqueTypes:
        if includeProc(item.name, item.source).matchesNativeSourcePaths(sourcePaths, name):
          configured.incl symbol
          opaques.incl symbol
      if not sourceType.cursorIsNil and
          not sourceType.findChildTag("genericparams").cursorIsNil:
        continue
      if base.len > 0:
        candidates.add (symbol, name, base, sourcePaths[0], identity, false)
    modules.add move module
  if candidates.len == 0: return
  # Canonicalize both configured roots and the names used in inheritance.
  for symbol in toSeq(opaques.items):
    opaques.incl resolveAlias(symbol, aliases)
  for symbol in toSeq(configured.items):
    configured.incl resolveAlias(symbol, aliases)
  let used = usedSourceTypes(modules, declarations, typeOwners, configured)
  for candidate in candidates.mitems:
    candidate.base = resolveAlias(candidate.base, aliases)
    while candidate.base in privateBases and candidate.base notin opaques:
      candidate.privateBase = true
      candidate.base = resolveAlias(privateBases[candidate.base], aliases)
  var changed = true
  while changed:
    changed = false
    for candidate in candidates:
      if candidate.symbol in configured or
          (candidate.base notin standIns and candidate.base notin opaques):
        continue
      configured.incl candidate.symbol
      if candidate.base in opaques or candidate.privateBase or candidate.module in retainedModules:
        opaques.incl candidate.symbol
        if candidate.symbol in used:
          var opaque = opaqueType(candidate.name, candidate.source)
          opaque.inferred = true
          result.config.opaqueTypes.add opaque
      else:
        standIns.incl candidate.symbol
        if candidate.symbol in used:
          var standIn = importType(candidate.name, "", source = candidate.source, standIn = true)
          standIn.inferred = true
          result.config.typeImports.add standIn
      if candidate.symbol notin used:
        result.unused.incl candidate.symbol
      changed = true

proc withInferredStandIns*(
    config: NativeExportConfig, nimcacheDir, sourceRoot, mainSource: string
): NativeExportConfig =
  config.inferNativeTypes(nimcacheDir, sourceRoot, mainSource).config

proc nativeOpaqueExports*(
    nimcacheDir, sourceRoot, mainSource: string, config: NativeExportConfig,
    includeShared = false, configInferred = false,
): seq[NativeOpaqueExport] =
  ## ``configInferred`` marks a ``config`` that already holds the result of
  ## ``inferNativeTypes``, which rescans every semantic module.
  let config =
    if configInferred: config
    else: config.withInferredStandIns(nimcacheDir, sourceRoot, mainSource)
  var selectors: seq[tuple[item: NativeOpaqueType, shared, standIn: bool]]
  for item in config.opaqueTypes:
    selectors.add (item, false, false)
  if includeShared:
    for item in config.typeImports:
      if item.subclassable:
        var selector = opaqueType(item.name, item.source)
        selector.inferred = item.inferred
        selectors.add (selector, true, item.standIn)
  if selectors.len == 0: return
  let active = activeSemanticModules(nimcacheDir, mainSource)
  let compilerPaths = nativeCompilerSearchPaths(nimcacheDir)
  var selectorsByName: Table[string, seq[int]]
  for index, (selector, _, _) in selectors:
    selectorsByName.mgetOrPut(selector.name, @[]).add index
  var matches = newSeq[seq[NativeOpaqueExport]](selectors.len)
  for path in semanticBifPaths(nimcacheDir):
    let identity = bifModuleSuffix(path)
    if active.len > 0 and identity notin active:
      continue
    var module = loadNativeBif(path)
    let source = module.readModuleSource().normalizedAbsolutePath
    let sourcePaths = sourceSelectorPaths(source, sourceRoot, compilerPaths)
    for symbol, visibility, declaration in module.declarations:
      if visibility != ivExported or semanticModule(symbol) != identity:
        continue
      let name = symbol.semanticName
      if name notin selectorsByName or declaration.findChildTag("type").cursorIsNil:
        continue
      for index in selectorsByName[name]:
        let (selector, shared, standIn) = selectors[index]
        if not includeProc(selector.name, selector.source).matchesNativeSourcePaths(
            sourcePaths, name):
          continue
        let sourceType = declaration.findChildTag("type0")
        if not sourceType.cursorIsNil and not sourceType.findChildTag("genericparams").cursorIsNil:
          if shared:
            fail("subclassable native type " & selector.name &
              " requires a concrete reference; select a named specialization in typeImports")
          fail("opaque native type " & selector.name & " is generic; declare a named " &
            "specialization such as `Float" & selector.name & "* = " & selector.name &
            "[float32]` and select that name in opaqueTypes")
        if standIn and declaration.refObjectBody.cursorIsNil:
          fail("stand-in native type " & selector.name &
            " must be declared as `ref object`")
        matches[index].add NativeOpaqueExport(
          sourcePath: source,
          typeName: selector.name,
          nifSymbol: symbol,
          hookPrefix: "binny_opaque_" & symbol.mangleCName,
          subclassable: shared,
          standIn: standIn,
          inferred: selector.inferred,
          fieldNames: if standIn: declaration.exportedFieldNames else: @[],
          fieldDefaults: if standIn: declaration.fieldDefaults else: @[],
        )
  for index, (selector, shared, _) in selectors:
    if matches[index].len != 1:
      fail(
        "native opaque type " & selector.name &
          " requires exactly one source-owned match"
      )
    let matched = matches[index][0]
    for previous in result:
      if previous.nifSymbol == matched.nifSymbol:
        if previous.subclassable != shared:
          fail("a type cannot be both imported and opaque: " & selector.name)
        fail("duplicate native opaque type: " & selector.name)
    result.add matched

proc applyExportConfig(
    symbols: openArray[NativeExportSymbol],
    sourceRoot: string,
    compilerPaths: openArray[string],
    exportConfig: NativeExportConfig,
    matchesParameters: ParameterMatcher,
    matchedExclusions: var seq[bool],
    resolvedGenerics = true,
): seq[NativeExportSymbol] =
  exportConfig.validateNativeExportConfig()
  if exportConfig.includeProcs.len == 0 and exportConfig.excludeProcs.len == 0:
    return @symbols

  var includedMatches = newSeq[bool](exportConfig.includeProcs.len)
  # Resolving filesystem paths inside the selector loop makes large APIs
  # quadratic in selectors and compiler import roots. Cache once per module.
  var sourcePaths: Table[string, seq[string]]
  for symbol in symbols:
    if symbol.sourcePath notin sourcePaths:
      sourcePaths[symbol.sourcePath] = sourceSelectorPaths(
        symbol.sourcePath, sourceRoot, compilerPaths
      )
    let
      name = semanticName(symbol.nifSymbol)
      candidates = sourcePaths[symbol.sourcePath]
    var included = exportConfig.includeProcs.len == 0
    for index, selector in exportConfig.includeProcs:
      if selector.matchesNativeSourcePaths(candidates, name) and
          (selector.typeArgs.len == 0 or
          selector.typeArgs == symbol.genericArgumentSelectors or
          selector.typeArgs == symbol.genericCompilerArgumentSelectors or
          not resolvedGenerics and symbol.genericOrigin.len > 0) and
          (selector.paramTypes.isNone or
           matchesParameters(symbol.nifSymbol, selector.paramTypes.get)):
        includedMatches[index] = true
        included = true
    var excluded = false
    for index, selector in exportConfig.excludeProcs:
      if selector.matchesNativeSourcePaths(candidates, name) and
          (selector.typeArgs.len == 0 or resolvedGenerics and
          (selector.typeArgs == symbol.genericArgumentSelectors or
           selector.typeArgs == symbol.genericCompilerArgumentSelectors)) and
          (selector.paramTypes.isNone or
           matchesParameters(symbol.nifSymbol, selector.paramTypes.get)):
        matchedExclusions[index] = true
        excluded = true
    if included and not excluded:
      result.add symbol

  if exportConfig.requireMatches and resolvedGenerics:
    proc describe(selector: NativeProcSelector): string =
      let source = if selector.source.len == 0: "*" else: selector.source
      result = source & ":" & selector.name
      if selector.typeArgs.len > 0:
        result.add "[" & selector.typeArgs.join(", ") & "]"
      if selector.paramTypes.isSome:
        result.add "(" & selector.paramTypes.get.join(", ") & ")"

    var missing: seq[string]
    for index, selector in exportConfig.includeProcs:
      if not includedMatches[index]:
        missing.add "include " & selector.describe
    for index, selector in exportConfig.excludeProcs:
      if not matchedExclusions[index]:
        missing.add "exclude " & selector.describe
    if missing.len > 0:
      fail(
        "native export selectors matched no public procedures:\n  " &
          missing.join("\n  ")
      )

proc routineCanRaise*(declaration: Cursor): bool =
  ## Reports whether a resolved routine effect list is non-empty or unknown.
  ## Only a present, known-empty exception slot proves that a routine cannot
  ## raise. This keeps missing or future BIF shapes on the safe side.
  let formals =
    if declaration.kind == TagLit and declaration.tagName == "formalparams":
      declaration
    else:
      declaration.findDescendantTag("formalparams")
  if formals.cursorIsNil:
    return true

  let effects = formals.findChildTag("arglist")
  if effects.cursorIsNil:
    return true

  var effectParts = effects.childCursor()
  for _ in 0 ..< 2:
    if not effectParts.hasMore:
      return true
    effectParts.skip
  if not effectParts.hasMore or effectParts.kind != TagLit or
      effectParts.tagName notin ["arglist", "bracket"]:
    return true

  var exceptions = effectParts.childCursor()
  for _ in 0 ..< 2:
    if not exceptions.hasMore:
      return true
    exceptions.skip
  result = exceptions.hasMore

proc rejectForbiddenExceptions(
    symbols: openArray[NativeExportSymbol], sourceRoot: string,
    exportConfig: NativeExportConfig,
) =
  if not exportConfig.forbidExceptions:
    return
  let root = normalizedAbsolutePath(sourceRoot)
  var raising: seq[string]
  for symbol in symbols:
    if symbol.mayRaise:
      raising.add relativePath(symbol.sourcePath, root).replace('\\', '/') & ":" &
        symbol.nifSymbol.semanticName
  if raising.len > 0:
    raising.sort()
    fail(
      "native export configuration forbids exceptions, but these procedures " &
        "may raise:\n  " & raising.join("\n  ") &
        "\nAnnotate non-raising procedures with {.raises: [].} or exclude them."
    )

proc publicRoutineSymbols*(
    nimcacheDir, sourceRoot: string, exportConfig = NativeExportConfig(), mainSource = "",
    includeBorrowed = false,
): seq[NativeExportSymbol] =
  ## Returns public, runtime routine declarations owned by application modules.
  ##
  ## ``sourceRoot`` bounds the application: public routines from the compiler
  ## and external dependencies in the same nimcache are deliberately excluded.
  ## ``mainSource`` bounds concrete generic instances to its semantic import
  ## graph. Prepared C builds retain this source in their build state.
  ## ``includeBorrowed`` also returns consumer-side borrowing declarations;
  ## they must never be rooted or resolved as native entry points.
  let root = normalizedAbsolutePath(sourceRoot)
  let compilerPaths = nativeCompilerSearchPaths(nimcacheDir)
  var paths: seq[string]
  for path in semanticBifPaths(nimcacheDir):
    paths.add path
  paths.sort()

  var evidence: GenericEvidence
  proc loadEvidence() =
    if evidence.sources.len == 0:
      for path in paths:
        var module = loadNativeBif(path)
        evidence.addModule(module, bifModuleSuffix(path), module.readModuleSource())

  var return_type_exclusions: Table[string, string]
  proc excludedReturnType(declaration: Cursor): string =
    if exportConfig.excludeReturnTypes.len == 0:
      return
    loadEvidence()
    for nominal in evidence.returnTypeNominals(declaration):
      if nominal notin return_type_exclusions:
        let source = evidence.sources.getOrDefault(nominal.semanticModule)
        var excluded = ""
        for selector in exportConfig.excludeReturnTypes:
          if includeProc(selector.name, selector.source).matchesNativeSource(
              source, sourceRoot, compilerPaths, nominal.semanticName):
            excluded = nominal.semanticName & " (" & source & ")"
        return_type_exclusions[nominal] = excluded
      if return_type_exclusions[nominal].len > 0:
        return return_type_exclusions[nominal]

  type TypeSpelling = tuple[relative, package: string]
  var source_spellings: Table[string, TypeSpelling]
  proc selectorSpelling(expression: string, sources: openArray[string]): TypeSpelling =
    result.relative = expression.replace("`", "")
    result.package = result.relative
    for source in sources:
      if source notin source_spellings:
        source_spellings[source] = (
          relativePath(normalizedAbsolutePath(source), root).replace('\\', '/'),
          compilerRelativeSourcePath(source, sourceRoot, compilerPaths),
        )
    for identity, source in evidence.sources:
      if source in sources:
        let prefix = "binnyGenericModule_" & identity & "."
        let spelling = source_spellings[source]
        result.relative = result.relative.replace(prefix, spelling.relative & ":")
        result.package = result.package.replace(prefix, spelling.package & ":")

  var instances: seq[tuple[symbol: string, origin: string, declaration: Cursor]]
  var generic_origins: Table[string, string]
  var generic_may_raise: Table[string, bool]
  let state_path = nimcacheDir / "binny_native_build.json"
  let recorded_source = if fileExists(state_path):
                          parseFile(state_path).getOrDefault("mainSource").getStr
                        else: ""
  let active_modules = activeSemanticModules(nimcacheDir,
    if mainSource.len > 0: mainSource else: recorded_source)

  for path in paths:
    var module = loadNativeBif(path)
    let source = module.readModuleSource()
    if source.len == 0:
      continue
    let absoluteSource = normalizedAbsolutePath(source)
    if not pathIsWithin(absoluteSource, root) and exportConfig.includeProcs.len == 0:
      continue

    let moduleSuffix = bifModuleSuffix(path)
    for name, visibility, declaration in module.declarations:
      let origin = declaration.instantiatedFrom
      if origin.len > 0 and declaration.isRoutineDeclaration and
          (active_modules.len == 0 or moduleSuffix in active_modules):
        instances.add (name, origin, declaration)
      if visibility == ivExported and semanticModule(name) == moduleSuffix:
        var children = declaration.childCursor()
        while children.hasMore:
          if children.kind == TagLit and children.tagName in routineKinds and
              not children.findChildTag("genericparams").cursorIsNil:
            generic_origins[name] = absoluteSource
            generic_may_raise[name] = declaration.routineCanRaise
          children.skip
      if visibility == ivExported and semanticModule(name) == moduleSuffix and
          declaration.isRoutineDeclaration:
        var inlineRoutine = false
        let typeDesc = declaration.findChildTag("td")
        if not typeDesc.cursorIsNil:
          var typeParts = typeDesc.childCursor()
          while typeParts.hasMore:
            if typeParts.kind == Ident and typeParts.strVal == "inline":
              inlineRoutine = true
            typeParts.skip
        var implementation: Cursor
        var borrowedRoutine = false
        var children = declaration.childCursor()
        while children.hasMore:
          if children.kind == TagLit and children.tagName in routineKinds and
              not children.findChildTag("ht").cursorIsNil:
            implementation = children
            let pragmas = children.findChildTag("pragma")
            borrowedRoutine = not pragmas.cursorIsNil and pragmas.hasDescendantIdent("borrow")
            inlineRoutine = inlineRoutine or
              (not pragmas.cursorIsNil and pragmas.hasDescendantIdent("inline"))
          children.skip
        let position = declaration.rawLineInfo
        result.add NativeExportSymbol(
          sourcePath: absoluteSource, nifSymbol: name,
          backendNifSymbol: methodDispatcherSymbol(declaration),
          mayRaise: declaration.routineCanRaise,
          inlineRoutine: inlineRoutine,
          borrowedRoutine: borrowedRoutine,
          iteratorRoutine: not declaration.findChildTag("iterator").cursorIsNil,
          sourceLine: int(position.line), sourceColumn: int(position.col),
          declarationFile: declaration.lineInfoFile,
        )
        if not implementation.cursorIsNil:
          let expansion = implementation.rawLineInfo
          result[^1].expansionFile = implementation.lineInfoFile
          result[^1].expansionLine = int(expansion.line)
          result[^1].expansionColumn = int(expansion.col)
  var generic_instances: seq[NativeExportSymbol]
  var concrete_declarations: Table[string, Cursor]
  for instance in instances:
    if instance.origin in generic_origins:
      # Instances with `typedesc` parameters stay in the producer; callers
      # reach them through ordinary routines that instantiate them.
      loadEvidence()
      if evidence.hasTypeDescParameter(instance.declaration):
        continue
      concrete_declarations[instance.symbol] = instance.declaration
      let position = instance.declaration.rawLineInfo
      generic_instances.add NativeExportSymbol(
        sourcePath: generic_origins[instance.origin], nifSymbol: instance.symbol,
        mayRaise:
          if instance.declaration.findDescendantTag("formalparams").cursorIsNil:
            generic_may_raise[instance.origin]
          else:
            instance.declaration.routineCanRaise,
        genericOrigin: instance.origin, sourceLine: int(position.line),
        sourceColumn: int(position.col),
        # Includes retain their declaration file, distinct from the owning module.
        declarationFile: instance.declaration.lineInfoFile,
        iteratorRoutine: not instance.declaration.findChildTag("iterator").cursorIsNil,
      )

  var parameter_spellings: Table[string, Option[seq[TypeSpelling]]]
  proc matchesParameters(symbol: string, types: seq[string]): bool =
    if symbol notin parameter_spellings:
      loadEvidence()
      let declaration =
        if symbol in concrete_declarations: concrete_declarations[symbol]
        else: evidence.originDeclaration(symbol)
      var spellings: seq[TypeSpelling]
      try:
        var sources: seq[string]
        let parameters = evidence.overloadParameterTypes(
          declaration, sources, allowPrivateNominals = true)
        for parameter in parameters:
          spellings.add selectorSpelling(parameter, sources)
        parameter_spellings[symbol] = some(spellings)
      except GenericExportError:
        # An unsupported signature cannot satisfy an exact parameter filter.
        parameter_spellings[symbol] = none(seq[TypeSpelling])
    let spellings = parameter_spellings[symbol]
    if spellings.isNone or spellings.get.len != types.len:
      return false
    for index, spelling in spellings.get:
      if types[index] notin [spelling.relative, spelling.package]:
        return false
    result = true

  var matched_exclusions = newSeq[bool](exportConfig.excludeProcs.len)
  if generic_instances.len > 0:
    # Retain matches for exclusions that already removed a concrete instance.
    let selected = applyExportConfig(
      result & generic_instances, sourceRoot, compilerPaths, exportConfig, matchesParameters,
      matched_exclusions, resolvedGenerics = false,
    )
    var selected_ids = initHashSet[string]()
    for routine in selected:
      if routine.genericOrigin.len > 0: selected_ids.incl routine.nifSymbol
    if selected_ids.len > 0:
      loadEvidence()
      var seen = initHashSet[string]()
      for instance in instances:
        if instance.symbol notin selected_ids: continue
        var routine: NativeExportSymbol
        for candidate in generic_instances:
          if candidate.nifSymbol == instance.symbol: routine = candidate
        if excludedReturnType(instance.declaration).len > 0 and
            (exportConfig.includeProcs.len == 0 or routine.selectedOnlyByNamePattern(
              sourceRoot, compilerPaths, exportConfig, matchesParameters)):
          # Keep the match until final selection, without requiring consumers
          # to spell arguments of a return type they deliberately excluded.
          result.add routine
        else:
          try:
            routine.genericArguments = evidence.specializationArguments(
              evidence.originDeclaration(instance.origin), instance.declaration,
              routine.genericSources,
              allowPrivateNominals = excludedReturnType(instance.declaration).len > 0)
          except GenericExportError:
            # A name pattern selects the specializations consumers can spell.
            # The producer may also instantiate the routine with private types.
            if routine.selectedOnlyByNamePattern(
                sourceRoot, compilerPaths, exportConfig, matchesParameters):
              continue
            raise
          routine.genericSignature = routine.nifSymbol.semanticName &
            evidence.signatureKey(instance.declaration)
          for argument in routine.genericArguments:
            let spelling = selectorSpelling(argument, routine.genericSources)
            routine.genericArgumentSelectors.add spelling.relative
            routine.genericCompilerArgumentSelectors.add spelling.package
          let key = routine.genericOrigin & "\x1f" & routine.genericArguments.join("\x1f")
          if key notin seen:
            seen.incl key
            result.add routine
  # A macro can give multiple generated overloads both the same name position
  # and the same expansion site. Ask the compiler to compare their formal types.
  type RoutineLocation = tuple
    name, declarationFile, expansionFile: string
    line, column, expansionLine, expansionColumn: int
  proc location(routine: NativeExportSymbol): RoutineLocation =
    (routine.nifSymbol.semanticName, routine.declarationFile, routine.expansionFile,
     routine.sourceLine, routine.sourceColumn, routine.expansionLine, routine.expansionColumn)
  proc genericLocation(routine: NativeExportSymbol): RoutineLocation =
    # Concrete instances retain the name position but not the expansion site.
    result = routine.location
    result.expansionFile = ""
    result.expansionLine = 0
    result.expansionColumn = 0
  var locationCounts = initCountTable[RoutineLocation]()
  var genericLocationCounts = initCountTable[RoutineLocation]()
  for routine in result:
    if routine.genericOrigin.len == 0:
      locationCounts.inc routine.location
      genericLocationCounts.inc routine.genericLocation
  if generic_instances.len > 0:
    # Generic declarations are absent from the runtime routine list. Count
    # their origins, including overloads the producer did not instantiate.
    for origin in generic_origins.keys:
      let
        declaration = evidence.originDeclaration(origin)
        position = declaration.rawLineInfo
      genericLocationCounts.inc (origin.semanticName, declaration.lineInfoFile, "",
        int(position.line), int(position.col), 0, 0)
  result = applyExportConfig(
    result, sourceRoot, compilerPaths, exportConfig, matchesParameters, matched_exclusions
  )
  if exportConfig.excludeReturnTypes.len > 0:
    loadEvidence()
    var eligible: seq[NativeExportSymbol]
    for routine in result:
      let declaration =
        if routine.nifSymbol in concrete_declarations:
          concrete_declarations[routine.nifSymbol]
        else:
          evidence.originDeclaration(routine.nifSymbol)
      let excluded = excludedReturnType(declaration)
      if excluded.len == 0:
        eligible.add routine
      elif exportConfig.includeProcs.len > 0 and not routine.selectedOnlyByNamePattern(
          sourceRoot, compilerPaths, exportConfig, matchesParameters):
        fail("routine " & routine.nifSymbol.semanticName & " (" & routine.sourcePath &
          ") returns " & excluded & ", excluded by excludeReturnTypes; remove the " &
          "return type exclusion to export this routine explicitly")
    result = eligible
  var callable: seq[NativeExportSymbol]
  for routine in result:
    # Default exports can reconstruct private signature types as anonymous
    # ABI declarations. Apply the public-name policy to explicit selections.
    if not routine.borrowedRoutine and exportConfig.includeProcs.len > 0:
      loadEvidence()
      let declaration =
        if routine.nifSymbol in concrete_declarations:
          concrete_declarations[routine.nifSymbol]
        else:
          evidence.originDeclaration(routine.nifSymbol)
      let private_type = evidence.privateSignatureType(declaration)
      if private_type.len > 0:
        if routine.selectedOnlyByNamePattern(
            sourceRoot, compilerPaths, exportConfig, matchesParameters):
          continue
        var kind = "proc"
        for candidate in routineKinds:
          if not declaration.findChildTag(candidate).cursorIsNil:
            kind = candidate
            break
        fail("type " & private_type.semanticName & " needs a public type declaration; " &
          "required by " & kind & " " & routine.nifSymbol.semanticName & " (" &
          relativePath(routine.sourcePath, root).replace('\\', '/') & ")")
    if routine.borrowedRoutine:
      loadEvidence()
      let declaration = evidence.originDeclaration(routine.nifSymbol)
      try:
        var sources: seq[string]
        let signature = evidence.routineSignatureTypes(declaration, sources)
        # Borrowing must resolve to the same implementation in the consumer.
        # System operators (including dollars) are implicitly in scope there.
        var target: Cursor
        var child = declaration.childCursor()
        while child.hasMore:
          if child.kind == TagLit and child.tagName in routineKinds and
              not child.findChildTag("ht").cursorIsNil:
            target = child.findLastChildKind(Symbol)
          child.skip
        let target_source = if target.cursorIsNil: ""
                            else: evidence.sources.getOrDefault(target.symName.semanticModule)
        if not (target_source.replace('\\', '/').endsWith("/lib/system.nim") or
            target_source.replace('\\', '/').endsWith("/lib/system/dollars.nim")):
          fail("borrowed routine " & routine.nifSymbol.semanticName &
            " requires a producer-side borrowing target unavailable to the consumer")
        for opaque in exportConfig.opaqueTypes:
          for identity, source in evidence.sources:
            if includeProc(opaque.name, opaque.source).matchesNativeSource(
                source, sourceRoot, compilerPaths, opaque.name):
              let name = "binnyGenericModule_" & identity & ".`" & opaque.name & "`"
              if signature.anyIt(name in it):
                fail("borrowed routine " & routine.nifSymbol.semanticName &
                  " requires the distinct declaration of opaque type " & opaque.name)
        if includeBorrowed:
          callable.add routine
      except GenericExportError, NativeStaticLibError:
        if exportConfig.includeProcs.len > 0 and not routine.selectedOnlyByNamePattern(
            sourceRoot, compilerPaths, exportConfig, matchesParameters):
          fail("cannot generate consumer borrowing for " & routine.nifSymbol.semanticName &
            ": " & getCurrentExceptionMsg())
    else:
      callable.add routine
  result = callable
  result.rejectForbiddenExceptions(sourceRoot, exportConfig)
  for routine in result.mitems:
    let generic_instance = routine.genericOrigin.len > 0
    if (generic_instance and genericLocationCounts[routine.genericLocation] > 1) or
        (not generic_instance and locationCounts[routine.location] > 1):
      loadEvidence()
      routine.matchParameterTypes = true
      routine.overloadParameters = evidence.overloadParameterTypes(
        if generic_instance: concrete_declarations[routine.nifSymbol]
        else: evidence.originDeclaration(routine.nifSymbol), routine.genericSources)
  var signatures: Table[string, string]
  for routine in result:
    if routine.genericOrigin.len == 0: continue
    if routine.genericSignature in signatures:
      fail("concrete generic exports have indistinguishable call signatures: " &
        signatures[routine.genericSignature] & " and " & routine.nifSymbol &
        "; select the specialization with typeArgs")
    signatures[routine.genericSignature] = routine.nifSymbol

proc nativeHookSymbols*(nimcacheDir, sourceRoot: string): seq[NativeHookSymbol] =
  ## Returns custom and forbidden ownership hooks belonging to public app types.
  let root = normalizedAbsolutePath(sourceRoot)
  var paths: seq[string]
  for path in semanticBifPaths(nimcacheDir):
    paths.add path
  paths.sort()

  for path in paths:
    var module = loadNativeBif(path)
    let source = module.readModuleSource()
    if source.len == 0:
      continue
    let absoluteSource = normalizedAbsolutePath(source)
    if not pathIsWithin(absoluteSource, root):
      continue

    let moduleSuffix = bifModuleSuffix(path)
    var publicTypes: Table[string, string]
    for name, visibility, declaration in module.declarations:
      if visibility == ivExported and semanticModule(name) == moduleSuffix and
          not declaration.findChildTag("type").cursorIsNil:
        let typeSymbol = declaration.declarationTypeSymbol()
        if typeSymbol.len > 0:
          publicTypes[typeSymbol] = name.semanticName

    for name, visibility, declaration in module.declarations:
      if visibility == ivHidden and semanticModule(name) == moduleSuffix and
          name.symbolBase in hookKinds and declaration.isSourceRoutineDeclaration:
        let typeSymbol = declaration.firstParameterType()
        if typeSymbol in publicTypes:
          result.add NativeHookSymbol(
            sourcePath: absoluteSource,
            typeSymbol: typeSymbol,
            typeName: publicTypes[typeSymbol],
            hookKind: name.symbolBase,
            nifSymbol: name,
            forbidden: declaration.hasDescendantIdent("error"),
          )

proc readCDefinitions(path: string): seq[CDefinition] =
  var artifact = nifcoreparse.parseFromFile(path)
  var cursor = artifact.beginRead()
  if cursor.kind != TagLit or cursor.tagName != "stmts":
    cursor.endRead()
    fail("invalid C NIF artifact: " & path)

  var children = cursor.childCursor()
  while children.hasMore:
    if children.kind == TagLit and children.tagName == "cdef":
      var fields = children.childCursor()
      var definition: CDefinition
      if fields.hasMore and fields.kind == SymbolDef:
        definition.cSymbol = fields.symName
        fields.skip
      if fields.hasMore:
        case fields.kind
        of Ident:
          definition.flags = fields.strVal
        of Symbol:
          definition.flags = fields.symName
        of DotToken:
          discard
        else:
          discard
        fields.skip
      if fields.hasMore and fields.kind == StrLit:
        definition.nifSymbol = fields.strVal
      if definition.cSymbol.len > 0 and definition.nifSymbol.len > 0:
        result.add definition
    children.skip
  cursor.endRead()

func withRootFlag(flags: string): string =
  if 'x' in flags:
    return flags
  result = flags & "x"

proc replaceDefinitionFlags(content: var string, definition: CDefinition): bool =
  let
    oldFlags = if definition.flags.len == 0: "." else: definition.flags
    newFlags = definition.flags.withRootFlag
    oldPrefix = "(cdef :" & definition.cSymbol & " " & oldFlags & " "
    newPrefix = "(cdef :" & definition.cSymbol & " " & newFlags & " "
    position = content.find(oldPrefix)
  if position < 0:
    fail("C NIF definition changed while rooting " & definition.cSymbol)
  if content.find(oldPrefix, position + oldPrefix.len) >= 0:
    fail("duplicate C NIF definition in one artifact: " & definition.cSymbol)
  content[position ..< position + oldPrefix.len] = newPrefix
  result = true

iterator incrementalCArtifacts(nimcacheDir: string): string =
  ## The ``.c.nif`` files of the program IC last built. The backend directory
  ## also keeps files from earlier builds: starting ``nim ic`` from another
  ## working directory renames every generated C file, for example. IC lists
  ## the current program's files in ``ic.backend.live.txt``.
  let
    backendDir = incrementalBackendDir(nimcacheDir)
    manifest = backendDir / "ic.backend.live.txt"
  if fileExists(manifest):
    for line in readFile(manifest).splitLines():
      # Resolve each entry in this directory in case the cache was moved.
      let name = line.strip().extractFilename
      if name.endsWith(".c.nif") and fileExists(backendDir / name):
        yield backendDir / name
  else:
    for path in walkFiles(backendDir / "*.c.nif"):
      yield path

proc isSupersededIncrementalMainArtifact(nimcacheDir, path: string): bool =
  let statePath = nimcacheDir / "binny_native_build.json"
  if not fileExists(statePath):
    return false
  let state = parseFile(statePath)
  if state.getOrDefault("backend").getStr != "ic":
    return false
  let mainSource = state.getOrDefault("mainSource").getStr
  result = mainSource.len > 0 and path.extractFilename ==
    "@m" & mainSource.extractFilename & ".c.nif"

proc resolveIncrementalNativeSymbols(
    nimcacheDir: string, symbols: openArray[NativeExportSymbol]
): seq[NativeExportSymbol] =
  ## Matches semantic routines to their exact incremental-backend C names.
  result = @symbols
  let
    statePath = nimcacheDir / "binny_native_build.json"
    state = if fileExists(statePath): parseFile(statePath) else: newJObject()
    thunks = state.getOrDefault("thunks")
  var indexes = initTable[string, seq[int]]()
  for index, symbol in result:
    if thunks != nil and thunks.hasKey(symbol.thunkKey):
      result[index].cSymbol = thunks[symbol.thunkKey].getStr
    else:
      indexes.mgetOrPut(symbol.backendSymbol, @[]).add index

  var matched = initHashSet[string]()
  var definitions = initHashSet[string]()
  for path in incrementalCArtifacts(nimcacheDir):
    if isSupersededIncrementalMainArtifact(nimcacheDir, path):
      continue
    for definition in readCDefinitions(path):
      definitions.incl definition.cSymbol
      if definition.nifSymbol in indexes:
        for index in indexes[definition.nifSymbol]:
          if result[index].cSymbol.len == 0:
            result[index].cSymbol = definition.cSymbol
          elif result[index].cSymbol != definition.cSymbol:
            fail(
              "one semantic routine has multiple backend names: " & definition.nifSymbol
            )
        matched.incl definition.nifSymbol

  var missing: seq[string]
  for symbol in result:
    if symbol.cSymbol.len > 0:
      if symbol.cSymbol notin definitions:
        missing.add symbol.nifSymbol
    elif symbol.backendSymbol notin matched:
      missing.add symbol.nifSymbol
  if missing.len > 0:
    missing.sort()
    fail("native routines have no backend definitions:\n  " & missing.join("\n  "))

func isCIdentifierCharacter(character: char): bool =
  character in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}

func cTokenPrefix(token: string): string =
  var marker = token.find("_u")
  while marker >= 0:
    var position = marker + 2
    let digitStart = position
    while position < token.len and token[position] in {'0' .. '9'}:
      inc position
    if position > digitStart and position + 1 < token.len and token[position] == '_' and
        token[position + 1] == '_':
      return token[0 .. position + 1]
    marker = token.find("_u", marker + 2)

func mangleCModuleSuffix(path: string): string =
  ## Mirrors Nim's uniqueModuleName encoding used as C symbol suffixes.
  let modulePath =
    if path.endsWith(".nim"):
      path[0 ..< path.len - ".nim".len]
    else:
      path
  for character in modulePath:
    case character
    of 'a' .. 'z', '0' .. '9':
      result.add character
    of '/', '\\':
      result.add 'Z'
    of '.':
      result.add 'O'
    else:
      result.addInt ord(character)

proc sourceCModuleSuffixes(sourcePath: string): seq[string] =
  ## Returns path suffixes that Nim may use when naming ``sourcePath``.
  ##
  ## The compiler makes the path relative to either the project, a search path,
  ## or a package root.  We do not have that compiler configuration here, but
  ## every such relative path ends in a suffix of the absolute source path.
  let components = normalizedAbsolutePath(sourcePath).replace('\\', '/').split('/')
  if components.len == 0:
    return
  let last = components.high
  for first in 0 .. last:
    let suffix = mangleCModuleSuffix(components[first .. last].join("/"))
    if suffix.len > 0 and suffix notin result:
      result.add suffix

proc sourceOwnedCBackendSymbols(
    candidates: HashSet[string], prefix, sourcePath, projectPath, libPath: string
): HashSet[string] =
  ## A prepared build has the exact C project path, not a guessed suffix length.
  let base = if libPath.len > 0 and pathIsWithin(sourcePath, libPath): libPath
             else: projectPath
  let suffixes =
    if base.len > 0:
      @[mangleCModuleSuffix(relativePath(sourcePath, base).replace('\\', '/'))]
    else:
      sourceCModuleSuffixes(sourcePath)
  for candidate in candidates:
    if candidate.len > prefix.len and candidate[prefix.len ..^ 1] in suffixes:
      result.incl candidate

func cBuildStatePath(nimcacheDir: string): string =
  nimcacheDir / "binny_native_build.json"

proc cBuildState(nimcacheDir: string): JsonNode =
  let path = cBuildStatePath(nimcacheDir)
  result = if fileExists(path): parseFile(path) else: newJObject()

proc nativeExceptionBridgeSymbol*(nimcacheDir: string): string =
  ## Returns the generated producer-side pending-exception endpoint, if any.
  let state = cBuildState(nimcacheDir)
  if state.hasKey("exceptionBridge"):
    return state["exceptionBridge"].getStr
  let thunks = state.getOrDefault("thunks")
  if thunks != nil and thunks.hasKey(exceptionBridgeStateKey):
    result = thunks[exceptionBridgeStateKey].getStr

proc findCBuildManifest(nimcacheDir, explicitPath: string): string =
  if explicitPath.len > 0:
    if not fileExists(explicitPath):
      fail("C build manifest is missing: " & explicitPath)
    return normalizedAbsolutePath(explicitPath)
  let state = cBuildState(nimcacheDir)
  if state.hasKey("manifest"):
    return findCBuildManifest(nimcacheDir, state["manifest"].getStr)
  var manifests: seq[string]
  for path in walkFiles(nimcacheDir / "*.json"):
    let description = parseFile(path)
    if description.kind == JObject and description.hasKey("compile") and
        description.hasKey("link") and description.hasKey("outputFile"):
      manifests.add path
  if manifests.len != 1:
    fail("expected one active C build manifest; pass cBuildManifest to prepareNativeRoutines")
  result = normalizedAbsolutePath(manifests[0])

proc activeCSources(nimcacheDir: string): seq[string] =
  let path = findCBuildManifest(nimcacheDir, "")
  let description = parseFile(path)
  if not description.hasKey("link") or description["link"].kind != JArray:
    fail("C build manifest has no link object list: " & path)
  let base = description.getOrDefault("currentDir").getStr(path.parentDir)
  for node in description["link"]:
    let objectPath = node.getStr
    let extension = objectPath.splitFile.ext
    if extension in [".o", ".obj"]:
      let source = objectPath[0 ..< objectPath.len - extension.len]
      let absoluteSource = if source.isAbsolute: source else: base / source
      if absoluteSource.endsWith(".c") and fileExists(absoluteSource) and
          absoluteSource notin result:
        result.add absoluteSource

proc compilerCLibPath(manifestPath: string): string =
  let description = parseFile(manifestPath)
  for entry in description["compile"]:
    let arguments = parseCmdLine(entry[1].getStr)
    for index, argument in arguments:
      let directory =
        if argument in ["-I", "/I"] and index + 1 < arguments.len: arguments[index + 1]
        elif argument.startsWith("-I") or argument.startsWith("/I"): argument[2 ..^ 1]
        else: ""
      if directory.len > 0 and fileExists(directory / "nimbase.h"):
        let path = normalizedAbsolutePath(directory)
        if result.len > 0 and result != path:
          fail("C build manifest uses multiple Nim library headers: " & manifestPath)
        result = path

proc cTokens(content: string): seq[string] =
  var position = 0
  while position < content.len:
    let character = content[position]
    if character in Whitespace:
      inc position
    elif character == '#' or (character == '/' and position + 1 < content.len and
        content[position + 1] == '/'):
      while position < content.len and content[position] != '\n':
        if content[position] == '\\' and position + 1 < content.len:
          position += 2
        else:
          inc position
    elif character == '/' and position + 1 < content.len and content[position + 1] == '*':
      let ending = content.find("*/", position + 2)
      position = if ending < 0: content.len else: ending + 2
    elif character in {'"', '\''}:
      inc position
      while position < content.len and content[position] != character:
        position += (if content[position] == '\\': 2 else: 1)
      if position < content.len:
        inc position
      result.add "literal"
    elif character.isCIdentifierCharacter:
      let start = position
      while position < content.len and content[position].isCIdentifierCharacter:
        inc position
      result.add content[start ..< position]
    else:
      result.add $character
      inc position

proc cFunctionDefinitions(path: string): seq[string] =
  let tokens = cTokens(readFile(path))
  var depth = 0
  for index, token in tokens:
    if depth == 0 and (
      token.cTokenPrefix.len > 0 or token.startsWith("binny_inline_") or
      token.startsWith("binny_generic_") or token.startsWith("binny_opaque_") or
      token.startsWith("binny_iterator_") or token.startsWith("binny_exception_") or
      token.startsWith("binny_raising_")
    ):
      var position = index + 1
      # Nim's N_NIMCALL/N_INLINE macros place the name inside their parentheses.
      if position < tokens.len and tokens[position] == ")":
        inc position
      if position < tokens.len and tokens[position] == "(":
        var parentheses = 1
        inc position
        while position < tokens.len and parentheses > 0:
          if tokens[position] == "(": inc parentheses
          elif tokens[position] == ")": dec parentheses
          inc position
        if position < tokens.len and tokens[position] == "{":
          result.add token
    if token == "{": inc depth
    elif token == "}": dec depth

proc cBackendSymbols(nimcacheDir: string): HashSet[string] =
  if cBuildState(nimcacheDir).getOrDefault("backend").getStr == "ic":
    # Incremental builds record every C definition in their `.c.nif` files.
    for path in incrementalCArtifacts(nimcacheDir):
      if not isSupersededIncrementalMainArtifact(nimcacheDir, path):
        for definition in readCDefinitions(path):
          result.incl definition.cSymbol
    return
  for path in activeCSources(nimcacheDir):
    for definition in cFunctionDefinitions(path):
      result.incl definition

proc compiledOpaqueExports*(
    nimcacheDir, sourceRoot, mainSource: string, config: NativeExportConfig,
    includeShared = false, configInferred = false,
): seq[NativeOpaqueExport] =
  result = nativeOpaqueExports(
    nimcacheDir, sourceRoot, mainSource, config, includeShared, configInferred
  )
  if result.len > 0:
    let definitions = cBackendSymbols(nimcacheDir)
    for opaque in result.mitems:
      opaque.rootRef = opaque.hookPrefix & "RefAbi" in definitions
      opaque.finalRef = opaque.hookPrefix & "HandleAbi" in definitions
      if opaque.subclassable and opaque.rootRef and opaque.hookPrefix & "VTableOffset" notin definitions:
        fail("rebuild the producer with subclassable enabled for " & opaque.typeName)
      if opaque.standIn and opaque.rootRef and opaque.hookPrefix & "DestroyPayload" notin definitions:
        fail("rebuild the producer with stand-in declarations enabled for " & opaque.typeName)

proc resolveCNativeSymbols(
    nimcacheDir: string, symbols: openArray[NativeExportSymbol]
): seq[NativeExportSymbol] =
  result = @symbols
  var moduleIndexes: Table[string, seq[int]]
  var candidates = newSeq[HashSet[string]](result.len)
  var missing: seq[string]
  let backendSymbols = cBackendSymbols(nimcacheDir)
  # Group definitions by mangled prefix once instead of rescanning every C
  # definition for each exported routine.
  var definitionsByPrefix: Table[string, HashSet[string]]
  for definition in backendSymbols:
    let prefix = definition.cTokenPrefix
    if prefix.len > 0:
      definitionsByPrefix.mgetOrPut(prefix, initHashSet[string]()).incl definition
  let state = cBuildState(nimcacheDir)
  let projectPath = state.getOrDefault("projectPath").getStr
  let libPath = state.getOrDefault("libPath").getStr
  let thunks = state.getOrDefault("thunks")
  var backendSources: Table[string, string]
  for index, symbol in result:
    if thunks != nil and thunks.hasKey(symbol.thunkKey):
      let thunk = thunks[symbol.thunkKey].getStr
      if thunk notin backendSymbols:
        fail("selected routine has no C forwarding thunk definition: " & symbol.nifSymbol)
      result[index].cSymbol = thunk
      continue
    let backendModule = symbol.backendSymbol.semanticModule
    var backendSource = symbol.sourcePath
    if backendModule != symbol.nifSymbol.semanticModule or symbol.genericOrigin.len > 0:
      if backendModule notin backendSources:
        var module = loadNativeBif(nimcacheDir / (backendModule & ".s.bif"))
        backendSources[backendModule] = module.readModuleSource()
      backendSource = backendSources[backendModule]
    let prefix = symbol.backendSymbol.cSymbolPrefix
    if prefix.len == 0:
      missing.add symbol.nifSymbol
    else:
      candidates[index] = definitionsByPrefix.getOrDefault(prefix)
      candidates[index] = sourceOwnedCBackendSymbols(
        candidates[index], prefix, backendSource, projectPath, libPath
      )
      if candidates[index].len == 0:
        missing.add symbol.nifSymbol
    moduleIndexes.mgetOrPut(backendModule, @[]).add index
  if missing.len > 0:
    missing.sort()
    fail("native routines have no C backend definitions:\n  " & missing.join("\n  "))

  for module, indexes in moduleIndexes:
    var commonSuffixes: HashSet[string]
    var first = true
    for index in indexes:
      let prefix = result[index].backendSymbol.cSymbolPrefix
      var suffixes: HashSet[string]
      for candidate in candidates[index]:
        suffixes.incl candidate[prefix.len ..^ 1]
      if first:
        commonSuffixes = suffixes
        first = false
      else:
        commonSuffixes = commonSuffixes * suffixes
    if commonSuffixes.len != 1:
      fail("cannot determine one C backend module suffix for " & module)
    let suffix = commonSuffixes.pop()
    for index in indexes:
      let candidate = result[index].backendSymbol.cSymbolPrefix & suffix
      if candidate notin candidates[index]:
        fail("C backend definition mismatch for " & result[index].nifSymbol)
      result[index].cSymbol = candidate

proc hasIncrementalCArtifacts*(nimcacheDir: string): bool =
  for _ in incrementalCArtifacts(nimcacheDir):
    return true

proc resolveNativeSymbols*(
    nimcacheDir: string, symbols: openArray[NativeExportSymbol]
): seq[NativeExportSymbol] =
  ## Matches semantic routines to exact names from either compiler C backend.
  let state = cBuildState(nimcacheDir)
  if nimcacheDir.hasIncrementalCArtifacts and
      (not fileExists(cBuildStatePath(nimcacheDir)) or
       state.getOrDefault("backend").getStr == "ic"):
    result = resolveIncrementalNativeSymbols(nimcacheDir, symbols)
  else:
    result = resolveCNativeSymbols(nimcacheDir, symbols)

proc resolveNativeHooks*(
    nimcacheDir: string, hooks: openArray[NativeHookSymbol]
): seq[NativeHookSymbol] =
  ## Adds exact backend names to custom hooks; forbidden hooks have no definition.
  result = @hooks
  var unresolved: seq[NativeExportSymbol]
  var indexes: seq[int]
  for index, hook in result:
    if not hook.forbidden:
      indexes.add index
      unresolved.add NativeExportSymbol(
        sourcePath: hook.sourcePath, nifSymbol: hook.nifSymbol
      )
  let resolved = resolveNativeSymbols(nimcacheDir, unresolved)
  for index, symbol in resolved:
    result[indexes[index]].cSymbol = symbol.cSymbol

proc nativeCRootSourcePath*(nimcacheDir: string): string =
  ## Returns the generated reachability-root module used by ``nim c`` builds.
  nimcacheDir / "binny_native_root.nim"

func nimStringLiteral(value: string): string =
  "\"" & value.replace("\\", "\\\\").replace("\"", "\\\"") & "\""

func nimQuotedIdentifier(value: string): string =
  "`" & value.replace("`", "") & "`"

proc exceptionBridgeName(nimcacheDir, mainSource: string): string =
  "binny_exception_" & bifModuleSuffix(
    findSemanticBifPath(nimcacheDir, mainSource)
  ).mangleCName

proc writeCBackendRoot(
    outputPath, mainSource: string,
    routines: openArray[NativeExportSymbol],
    hooks: openArray[NativeHookSymbol],
    opaqueExports: openArray[NativeOpaqueExport],
): JsonNode =
  result = newJObject()
  var hasRaisingRoutines = false
  for routine in routines:
    if routine.mayRaise:
      hasRaisingRoutines = true
    if routine.iteratorRoutine or routine.inlineRoutine or routine.genericOrigin.len > 0 or
        routine.mayRaise:
      let prefix = if routine.iteratorRoutine: "binny_iterator_"
                   elif routine.mayRaise: "binny_raising_"
                   elif routine.genericOrigin.len > 0: "binny_generic_" else: "binny_inline_"
      result[routine.thunkKey] = % (prefix & routine.nifSymbol.mangleCName)
  if hasRaisingRoutines:
    result[exceptionBridgeStateKey] = % exceptionBridgeName(
      outputPath.parentDir, mainSource
    )
  var routineNamesBySource: Table[string, seq[string]]
  # Import the producer even when the selected API consists only of dependencies.
  var sources = @[normalizedAbsolutePath(mainSource)]
  var hasSharedRefs = false
  for routine in routines:
    let source = normalizedAbsolutePath(routine.sourcePath)
    if source notin sources:
      sources.add source
    let name = routine.nifSymbol.semanticName
    if name notin routineNamesBySource.mgetOrPut(source, @[]):
      routineNamesBySource[source].add name
  for hook in hooks:
    let source = normalizedAbsolutePath(hook.sourcePath)
    if source notin sources:
      sources.add source
  for opaque in opaqueExports:
    if opaque.subclassable: hasSharedRefs = true
    if opaque.sourcePath notin sources:
      sources.add opaque.sourcePath
  sources.sort()

  var aliases: Table[string, string]
  var content = "## Generated by Binny to keep public native routines reachable.\n\n"
  content.add "import std/macros\n"
  if hasRaisingRoutines:
    content.add "var binnyPendingException {.threadvar.}: ref CatchableError\n"
  if result.len > 0:
    content.add """

proc binnySameParameters(candidate, expected: NimNode): bool {.compileTime.} =
  let actual = candidate.getTypeInst[0]
  let wanted = expected.getTypeInst[0]
  var position = 1
  for i in 1..<actual.len:
    for j in 0..<actual[i].len-2:
      if position >= wanted.len or not sameType(actual[i][j], wanted[position][0]):
        return false
      inc position
  result = position == wanted.len

template binnyTrySpecialize(candidate: untyped): untyped =
  when compiles(candidate): candidate
  else: nil

proc binnyCatch(body: NimNode): NimNode {.compileTime.} =
  when declared(binnyPendingException):
    result = quote do:
      try:
        `body`
      except CatchableError as error:
        binnyPendingException = error
  else:
    result = body

proc binnyInlineThunk(
    symbol: NimNode, exportName: string, mayRaise: bool
): NimNode {.compileTime.} =
  let implementation = symbol.getImpl
  let parameters = symbol.getTypeInst[0].copyNimTree
  var invocation = newCall(symbol)
  for index in 1..<parameters.len:
    let parameter = parameters[index]
    for nameIndex in 0..<parameter.len - 2:
      let argument = genSym(nskParam, "argument" & $(invocation.len - 1))
      parameter[nameIndex] = argument
      invocation.add argument
    parameter[^1] = newEmptyNode()
  var pragmas = newTree(nnkPragma)
  for pragma in implementation[4]:
    let name = if pragma.kind == nnkExprColonExpr: pragma[0] else: pragma
    if mayRaise and (name.eqIdent("raises") or name.eqIdent("noSideEffect") or
        name.eqIdent("noreturn")):
      continue
    if name.kind notin {nnkIdent, nnkSym} or $name notin [
      "base", "inline", "exportc", "extern", "dynlib", "importc", "header", "noinline", "used"
    ]:
      pragmas.add pragma.copyNimTree
  # Nim treats noinline as a calling convention that changes aggregate returns.
  # An exported, used thunk already has a callable symbol.
  pragmas.add ident("used")
  pragmas.add newColonExpr(ident("exportc"), newLit(exportName))
  let body = if parameters[0].kind == nnkEmpty: invocation
             else: newTree(nnkReturnStmt, invocation)
  result = newTree(nnkProcDef, ident(exportName), newEmptyNode(), newEmptyNode(),
    parameters, pragmas, newEmptyNode(),
    newStmtList(if mayRaise: binnyCatch(body) else: body))

proc binnyIteratorFactory(
    symbol: NimNode, exportName: string, mayRaise: bool
): NimNode {.compileTime.} =
  let signature = symbol.getTypeInst
  let parameters = signature[0].copyNimTree
  var closureIterator = false
  for pragma in signature[1]:
    if pragma.eqIdent("closure"):
      closureIterator = true
  var invocation = newCall(symbol)
  for index in 1..<parameters.len:
    let parameter = parameters[index]
    for nameIndex in 0..<parameter.len - 2:
      let argument = genSym(nskParam, "argument" & $(invocation.len - 1))
      parameter[nameIndex] = argument
      invocation.add argument
    parameter[^1] = newEmptyNode()
  let stop = genSym(nskParam, "binnyStop")
  if not closureIterator:
    parameters.add newIdentDefs(stop, bindSym("bool"))
  let iteratorType = newTree(nnkIteratorTy, parameters.copyNimTree,
    newTree(nnkPragma, ident("closure")))
  let item = genSym(nskForVar, "item")
  let resume = genSym(nskIterator, "resume")
  var loopBody = newStmtList(newTree(nnkYieldStmt, item))
  if not closureIterator:
    loopBody.add newTree(nnkIfStmt, newTree(nnkElifBranch, stop,
      newStmtList(newTree(nnkBreakStmt, newEmptyNode()))))
  let body = newTree(nnkForStmt, item, invocation, loopBody)
  let iteratorDef = newTree(nnkIteratorDef, resume, newEmptyNode(), newEmptyNode(),
    parameters, newTree(nnkPragma, ident("closure")), newEmptyNode(),
    newStmtList(if mayRaise: binnyCatch(body) else: body))
  result = newTree(nnkProcDef, ident(exportName), newEmptyNode(), newEmptyNode(),
    newTree(nnkFormalParams, iteratorType),
    newTree(nnkPragma, ident("used"), ident("noinline"),
      newColonExpr(ident("exportc"), newLit(exportName))), newEmptyNode(),
    newStmtList(iteratorDef, newTree(nnkReturnStmt, resume)))
  if closureIterator and not mayRaise:
    result[^1] = newStmtList(newTree(nnkReturnStmt, symbol))

"""
  for index, source in sources:
    let
      parts = source.splitFile
      modulePath = parts.dir / parts.name
      moduleAlias = "binnyRootModule" & $index
    aliases[source] = moduleAlias
    content.add "import " & modulePath.nimStringLiteral & " as " & moduleAlias & "\n"
    if source in routineNamesBySource:
      var names = routineNamesBySource[source]
      names.sort()
      content.add "from " & modulePath.nimStringLiteral & " import "
      for nameIndex, name in names:
        if nameIndex > 0:
          content.add ", "
        content.add name.nimQuotedIdentifier
      content.add "\n"

  if hasRaisingRoutines:
    let bridge = result[exceptionBridgeStateKey].getStr
    var raisingNames: seq[string]
    for routine in routines:
      if routine.mayRaise:
        raisingNames.add routine.nifSymbol.semanticName
    raisingNames.sort()
    content.add "\nwhen defined(features.binny.forbidExceptions):\n"
    content.add "  {.error: " & (
      "Binny native exports may raise (" & raisingNames.join(", ") &
        "); remove -d:features.binny.forbidExceptions or exclude them."
    ).nimStringLiteral & ".}\n"
    content.add "when not compileOption(\"exceptions\", \"goto\"):\n"
    content.add "  {.error: \"Binny raising native exports require --exceptions:goto.\".}\n"
    content.add "when not defined(useMalloc):\n"
    content.add "  {.error: \"Binny raising native exports require -d:useMalloc.\".}\n"
    content.add "when defined(gcOrc) or not (defined(gcArc) or defined(gcAtomicArc)):\n"
    content.add "  {.error: \"Binny raising native exports require ARC or atomic ARC; ORC is not supported.\".}\n"
    content.add "\nproc " & bridge &
      "(): ref CatchableError {.used, noinline, exportc: " &
      bridge.nimStringLiteral & ", raises: [].} =\n"
    content.add "  result = move(binnyPendingException)\n"

  if opaqueExports.len > 0:
    content.add "\nwhen defined(gcOrc) or not (defined(gcArc) or defined(gcAtomicArc)):\n"
    content.add "  {.error: \"Opaque native types require ARC/atomicARC; ORC tracing is not supported.\".}\n"
    content.add "when not defined(useMalloc):\n"
    content.add "  {.error: \"Opaque native types require -d:useMalloc.\".}\n"
  if hasSharedRefs:
    content.add "when not defined(c):\n"
    content.add "  {.error: \"Shared subclassable native references require the C backend.\".}\n"
    content.add nativeTypeInfoDeclarations
  if opaqueExports.anyIt(it.standIn):
    content.add """
macro binnyBaseObject(T: typedesc): untyped =
  ## The object payload inherited by the `ref object` type `T`.
  var impl = getTypeImpl(T)
  if impl.kind == nnkBracketExpr: impl = getTypeImpl(impl[1])
  if impl.kind == nnkRefTy: impl = getTypeImpl(impl[0])
  expectKind impl, nnkObjectTy
  if impl[1].kind == nnkEmpty: return bindSym"RootObj"
  result = impl[1][0]
  let base = result.getTypeImpl
  if base.kind == nnkRefTy: result = base[0]
"""
  for opaque in opaqueExports:
    let qualified =
      aliases[opaque.sourcePath] & "." & opaque.typeName.nimQuotedIdentifier
    let storage = opaque.hookPrefix & "Storage"
    if opaque.subclassable:
      content.add "\nwhen not (" & qualified & " is system.RootRef):\n"
      content.add "  {.error: " & ("subclassable native type must be a RootRef: " &
        opaque.typeName).nimStringLiteral & ".}\n"
    content.add "\ntype " & storage & " = " & qualified & "\n"
    content.add "\nwhen " & qualified & " is system.RootRef:\n"
    content.add "  proc " & opaque.hookPrefix &
      "RefAbi(): int {.used, exportc.} = " & rootRefAbiExpression & "\n"
    if opaque.subclassable:
      let payload = "typeof(default(" & qualified & ")[])"
      let info = "binnyTypeInfo(default(" & payload & "))"
      content.add "  proc " & opaque.hookPrefix &
        "TypeInfo(): ptr BinnyTypeInfo {.used, exportc.} = " & info & "\n"
      content.add "  proc " & opaque.hookPrefix &
        "VTableOffset(): int {.used, exportc.} = binnyVTableOffset(" & info & ")\n"
      content.add "  proc " & opaque.hookPrefix &
        "PayloadSize(): int {.used, exportc.} = sizeof(" & payload & ")\n"
      content.add "  proc " & opaque.hookPrefix &
        "PayloadAlignment(): int {.used, exportc.} = alignof(" & payload & ")\n"
      if opaque.standIn:
        # A stand-in mirrors this layout; destruction stays in the producer.
        content.add "  proc " & opaque.hookPrefix &
          "BasePayloadSize(): int {.used, exportc.} = sizeof(binnyBaseObject(" &
          qualified & "))\n"
        content.add "  proc " & opaque.hookPrefix &
          "DestroyPayload(value: pointer) {.used, exportc.} =\n"
        content.add "    `=destroy`(cast[ptr " & payload & "](value)[])\n"
        for field in opaque.fieldNames:
          content.add "  proc " & opaque.hookPrefix & "FieldOffset_" & field &
            "(): int {.used, exportc.} = offsetOf(" & payload & ", " &
            field.nimQuotedIdentifier & ")\n"
          content.add "  proc " & opaque.hookPrefix & "FieldSize_" & field &
            "(): int {.used, exportc.} = sizeof(default(" & payload & ")." &
            field.nimQuotedIdentifier & ")\n"
    elif hasSharedRefs:
      content.add "  proc " & opaque.hookPrefix &
        "IsInstance(value: system.RootRef): bool {.used, exportc.} = value of " & qualified & "\n"
    content.add "elif " & qualified & " is ref:\n"
    content.add "  proc " & opaque.hookPrefix &
      "HandleAbi(): int {.used, exportc.} = " & rootRefAbiExpression & "\n"
    content.add "  proc " & opaque.hookPrefix &
      "DestroyHandle(value: pointer) {.used, exportc.} =\n"
    content.add "    cast[ptr " & storage & "](value)[] = nil\n"
    content.add "  proc " & opaque.hookPrefix &
      "CopyHandle(dest, source: pointer) {.used, exportc.} =\n"
    content.add "    cast[ptr " & storage & "](dest)[] = cast[ptr " & storage &
      "](source)[]\n"
    content.add "else:\n"
    content.add "  proc " & opaque.hookPrefix &
      "Destroy(value: pointer) {.used, exportc.} =\n"
    content.add "    reset(cast[ptr " & storage & "](value)[])\n"
    content.add "  proc " & opaque.hookPrefix &
      "Copy(dest, source: pointer) {.used, exportc.} =\n"
    content.add "    cast[ptr " & storage & "](dest)[] = cast[ptr " & storage &
      "](source)[]\n"
    content.add "proc " & opaque.hookPrefix & "Size(): int {.used, exportc.} = sizeof(" &
      storage & ")\n"
    content.add "proc " & opaque.hookPrefix &
      "Alignment(): int {.used, exportc.} = alignof(" & storage & ")\n"

  var generic_modules: OrderedTable[string, string]
  for routine in routines:
    for source in routine.genericSources:
      discard generic_modules.hasKeyOrPut(source.normalizedAbsolutePath, "")
  if generic_modules.len > 0:
    var unresolved = generic_modules.len
    for path in semanticBifPaths(outputPath.parentDir):
      var module = loadNativeBif(path)
      let source = module.readModuleSource()
      if source.len == 0:
        continue
      let absolute_source = source.normalizedAbsolutePath
      if absolute_source in generic_modules and generic_modules[absolute_source].len == 0:
        generic_modules[absolute_source] = bifModuleSuffix(path)
        dec unresolved
        if unresolved == 0:
          break
    for source, identity in generic_modules:
      if identity.len == 0:
        fail("semantic BIF not found for: " & source)
      content.add "import " & (source.splitFile.dir / source.splitFile.name).nimStringLiteral &
        " as binnyGenericModule_" & identity & "\n"

  # `owner` identifies the semantic module even when a routine was included
  # from a file that may also be included by another module.
  if routines.len > 0:
    content.add """
{.push warning[Deprecated]: off.}
proc binnyOwnedBy(symbol: NimNode, source: string): bool {.compileTime.} =
  symbol.owner.lineInfoObj.filename == source
{.pop.}

proc binnyKeep(roots, symbols: NimNode, source: string) {.compileTime.} =
  for symbol in symbols:
    if not binnyOwnedBy(symbol, source):
      continue
    let implementation = symbol.getImpl
    if implementation.kind in {nnkProcDef, nnkFuncDef, nnkMethodDef, nnkConverterDef} and
        implementation[2].kind == nnkEmpty and
        implementation[6].kind notin {nnkEmpty, nnkSym}:
      roots.add newLetStmt(genSym(nskLet, "binnyRoot"), symbol)
"""

  # Keep literal bindSym calls in the producer's scope. Limit the amount of
  # work per macro so large libraries do not exhaust the compiler VM's limits.
  var batch_number, batch_size: int
  proc finishBatch() =
    if batch_size > 0:
      content.add "\nbinnyRootBatch" & $batch_number & "()\n"
      batch_size = 0

  proc addToBatch(statement: string) =
    const batchLimit = 256
    if batch_size == batchLimit:
      finishBatch()
    if batch_size == 0:
      inc batch_number
      content.add "\nmacro binnyRootBatch" & $batch_number &
        "(): untyped =\n  result = newStmtList()\n"
    content.add "  " & statement & "\n"
    inc batch_size

  var rootedNames = initHashSet[string]()
  for routine in routines:
    let
      source = normalizedAbsolutePath(routine.sourcePath)
      name = routine.nifSymbol.semanticName
      key = source & "\x1f" & name
    if key notin rootedNames:
      rootedNames.incl key
      addToBatch("binnyKeep(result, bindSym(" & name.nimStringLiteral &
        ", brForceOpen), " & source.nimStringLiteral & ")")
  finishBatch()

  if result.len > 0:
    content.add """
proc binnyCandidates(symbols: NimNode, source, file: string, line, column: int,
    expansion: string, expansionLine, expansionColumn: int): seq[NimNode] {.compileTime.} =
  for symbol in symbols:
    if not binnyOwnedBy(symbol, source):
      continue
    let implementation = symbol.getImpl
    if implementation.kind notin {nnkProcDef, nnkFuncDef, nnkMethodDef, nnkConverterDef, nnkIteratorDef}:
      continue
    let position = implementation[0].lineInfoObj
    if position.filename != file or position.line != line or position.column != column:
      continue
    if expansion.len > 0:
      let origin = implementation.lineInfoObj
      if origin.filename != expansion or origin.line != expansionLine or origin.column != expansionColumn:
        continue
    result.add symbol

proc binnyExport(candidates: seq[NimNode], name, exportName: string,
    isIterator, mayRaise: bool): NimNode {.compileTime.} =
  if candidates.len != 1:
    error("cannot identify native export " & name)
  if isIterator:
    result = binnyIteratorFactory(candidates[0], exportName, mayRaise)
  else:
    result = binnyInlineThunk(candidates[0], exportName, mayRaise)

"""
  for index, routine in routines:
    if routine.thunkKey in result:
      let
        source = normalizedAbsolutePath(routine.sourcePath)
        name = routine.nifSymbol.semanticName
        keepMacro = "binnyExportInline" & $index
        exportName = result[routine.thunkKey].getStr
        thunk_builder = if routine.iteratorRoutine: "binnyIteratorFactory" else: "binnyInlineThunk"
        declaration_file = if routine.declarationFile.len > 0: routine.declarationFile else: source
        candidates = "binnyCandidates(bindSym(" & name.nimStringLiteral & ", brForceOpen), " &
          source.nimStringLiteral & ", " & declaration_file.nimStringLiteral & ", " &
          $routine.sourceLine & ", " & $routine.sourceColumn & ", " &
          routine.expansionFile.nimStringLiteral & ", " & $routine.expansionLine & ", " &
          $routine.expansionColumn & ")"
      if routine.genericOrigin.len == 0 and not routine.matchParameterTypes:
        addToBatch("result.add binnyExport(" & candidates & ", " &
          routine.nifSymbol.nimStringLiteral & ", " & exportName.nimStringLiteral & ", " &
          $routine.iteratorRoutine & ", " & $routine.mayRaise & ")")
        continue
      # Generic and signature-dependent thunks require typed macro arguments.
      finishBatch()
      let
        match_specialization = routine.matchParameterTypes and routine.genericOrigin.len > 0
        macroParameter = if routine.matchParameterTypes: "expected: typed" else: ""
      content.add "\nmacro " & keepMacro & "(" & macroParameter & "): untyped =\n"
      if match_specialization:
        content.add "  result = newCall(bindSym(\"binnySpecialize" & $index & "\"), expected)\n"
      else:
        content.add "  result = newStmtList()\n"
      content.add "  for symbol in " & candidates & ":\n"
      if routine.genericOrigin.len > 0:
        let specialization_macro = "binnySpecialize" & $index
        # A typed macro receives the compiler's concrete routine symbol, so the
        # forwarding signature preserves ownership modifiers and overloads.
        content.add "    var specialization = newTree(nnkBracketExpr, symbol)\n"
        for argument in routine.genericArguments:
          content.add "    specialization.add parseExpr(" & argument.nimStringLiteral & ")\n"
        if match_specialization:
          content.add "    result.add newCall(bindSym(\"binnyTrySpecialize\"), specialization)\n"
        else:
          content.add "    result.add newCall(bindSym(" & specialization_macro.nimStringLiteral &
            "), specialization)\n"
      else:
        content.add "    if binnySameParameters(symbol, expected):\n"
        content.add "      result.add " & thunk_builder & "(symbol, " &
          exportName.nimStringLiteral & ", " & $routine.mayRaise & ")\n"
      if not match_specialization:
        content.add "  if result.len != 1:\n"
        content.add "    error(" & ("cannot identify native export " &
          routine.nifSymbol).nimStringLiteral & ")\n"
      if routine.genericOrigin.len > 0:
        let specialization_macro = "binnySpecialize" & $index
        # Place the typed helper before the macro that binds it.
        let insertion = content.rfind("\nmacro " & keepMacro)
        var specialization = "\nmacro " & specialization_macro
        if match_specialization:
          # Compare concrete signatures after the compiler resolves each
          # candidate; incompatible generic constraints yield nil instead.
          specialization.add "(expected: typed, candidates: varargs[typed]): untyped =\n"
          specialization.add "  result = newStmtList()\n"
          specialization.add "  for symbol in candidates:\n"
          specialization.add "    if symbol.kind == nnkSym and binnySameParameters(symbol, expected):\n"
          specialization.add "      result.add " & thunk_builder & "(symbol, " &
            exportName.nimStringLiteral & ", " & $routine.mayRaise & ")\n"
          specialization.add "  if result.len != 1:\n"
          specialization.add "    error(" & ("cannot identify native export " &
            routine.nifSymbol).nimStringLiteral & ")\n"
        else:
          specialization.add "(symbol: typed): untyped =\n"
          specialization.add "  result = " & thunk_builder & "(symbol, " &
            exportName.nimStringLiteral & ", " & $routine.mayRaise & ")\n"
        content.insert(specialization, insertion)
      if routine.matchParameterTypes:
        var parameters: seq[string]
        for i, typ in routine.overloadParameters: parameters.add "p" & $i & ": " & typ
        content.add "\n" & keepMacro & "(proc(" & parameters.join(", ") & ") = discard)\n"
      else:
        content.add "\n" & keepMacro & "()\n"

  finishBatch()

  var typeHooks: Table[string, seq[NativeHookSymbol]]
  for hook in hooks:
    typeHooks.mgetOrPut(hook.typeSymbol, @[]).add hook
  var typeSymbols: seq[string]
  for typeSymbol in typeHooks.keys:
    typeSymbols.add typeSymbol
  typeSymbols.sort()
  if typeSymbols.len > 0:
    content.add "\nvar binnyHookSource {.volatile.}: pointer\n"
  for index, typeSymbol in typeSymbols:
    let hooksForType = typeHooks[typeSymbol]
    if hooksForType.len == 0:
      continue
    let
      source = normalizedAbsolutePath(hooksForType[0].sourcePath)
      qualifiedType =
        aliases[source] & "." & hooksForType[0].typeName.nimQuotedIdentifier
      keepProc = "binnyKeepHooks" & $index
    content.add "\nproc " & keepProc & "() =\n"
    content.add "  var source {.noinit.}: " & qualifiedType & "\n"
    content.add "  var destination {.noinit.}: " & qualifiedType & "\n"
    content.add "  copyMem(addr source, binnyHookSource, sizeof(source))\n"
    content.add "  copyMem(addr destination, binnyHookSource, sizeof(destination))\n"
    for hook in hooksForType:
      if hook.forbidden:
        continue
      case hook.hookKind
      of "=destroy":
        discard
      of "=copy":
        content.add "  destination = source\n"
      of "=sink":
        content.add "  destination = move(source)\n"
      of "=dup":
        content.add "  discard dup(source)\n"
      of "=wasMoved":
        content.add "  wasMoved(source)\n"
      else:
        fail(
          "nim c reachability roots do not support hook " & hook.hookKind &
            "; use nim ic for this producer"
        )
    content.add "  binnyHookSource = addr source\n"
    content.add "\nlet binnyHookRoot" & $index & " = " & keepProc & "\n"

  let outputDir = outputPath.parentDir
  if outputDir.len > 0:
    createDir(outputDir)
  if not fileExists(outputPath) or readFile(outputPath) != content:
    writeFile(outputPath, content)

proc rootPublicRoutines*(
    nimcacheDir, sourceRoot, mainSource: string, exportConfig = NativeExportConfig()
): seq[NativeExportSymbol] =
  ## Roots public app routines and ownership hooks required by public types.
  ##
  ## Run this after the first ``nim ic`` backend pass. Running ``nim ic`` again
  ## then recomputes DCE and emits the public routines plus their dependencies.
  var exports = publicRoutineSymbols(nimcacheDir, sourceRoot, exportConfig, mainSource)
  for symbol in exports:
    if symbol.iteratorRoutine:
      fail("native iterator exports currently require the normal C backend: " & symbol.nifSymbol)
  for hook in nativeHookSymbols(nimcacheDir, sourceRoot):
    if not hook.forbidden:
      exports.add NativeExportSymbol(
        sourcePath: hook.sourcePath, nifSymbol: hook.nifSymbol
      )
  var indexes = initTable[string, seq[int]]()
  for index, symbol in exports:
    indexes.mgetOrPut(symbol.backendSymbol, @[]).add index

  type Artifact = object
    path: string
    definitions: seq[CDefinition]
    ownsMain: bool

  let absoluteMain = normalizedAbsolutePath(mainSource)
  let mainArtifact = "@m" & mainSource.extractFilename & ".c.nif"
  var artifacts: seq[Artifact]
  for path in incrementalCArtifacts(nimcacheDir):
    var artifact = Artifact(path: path)
    for definition in readCDefinitions(path):
      if definition.nifSymbol in indexes:
        var activeDefinition = false
        for index in indexes[definition.nifSymbol]:
          if exports[index].sourcePath != absoluteMain or
              path.extractFilename == mainArtifact:
            activeDefinition = true
          if exports[index].sourcePath == absoluteMain and
              path.extractFilename == mainArtifact:
            artifact.ownsMain = true
        if activeDefinition:
          artifact.definitions.add definition
    if artifact.definitions.len > 0:
      artifacts.add artifact
  artifacts.sort(
    proc(left, right: Artifact): int =
      if left.ownsMain != right.ownsMain:
        if left.ownsMain: 1 else: -1
      else:
        cmp(left.path, right.path)
  )

  for artifact in artifacts:
    var content = readFile(artifact.path)
    var changed = false
    for definition in artifact.definitions:
      if definition.nifSymbol in indexes:
        for index in indexes[definition.nifSymbol]:
          if exports[index].cSymbol.len == 0:
            exports[index].cSymbol = definition.cSymbol
          elif exports[index].cSymbol != definition.cSymbol:
            fail(
              "one semantic routine has multiple backend names: " & definition.nifSymbol
            )
        if 'x' notin definition.flags:
          changed = content.replaceDefinitionFlags(definition) or changed
    if changed:
      writeFile(artifact.path, content)

  var missing: seq[string]
  for symbol in exports:
    if symbol.cSymbol.len == 0:
      missing.add symbol.nifSymbol
  if missing.len > 0:
    missing.sort()
    fail("native routines have no backend definitions:\n  " & missing.join("\n  "))
  result = exports

proc prepareNativeRoutines*(
    nimcacheDir, sourceRoot, mainSource, cRootSource: string,
    exportConfig = NativeExportConfig(),
    cBuildManifest = "",
    incrementalCRoot = false,
    cLibPath = "",
): NativeCodegenBackend =
  ## Prepares public routines for a second compiler pass.
  ##
  ## Incremental builds root matching ``.c.nif`` definitions in place. Normal
  ## C builds receive a generated module that takes the address of each public
  ## routine and exercises required ownership hooks in an uncalled helper.
  ## Inline routines receive out-of-line thunks with their original signatures.
  ## Iterators receive factories for independent, lazy closure state machines.
  ## ``cBuildManifest`` selects the compiler JSON build description explicitly
  ## when the cache contains more than one; otherwise it must be unambiguous.
  ## ``incrementalCRoot`` gives incremental builds the same generated root as
  ## C builds, which supports opaque types and iterators. Compile that root
  ## with ``nim ic`` instead of the producer.
  ## ``cLibPath`` names the directory holding ``nimbase.h`` for a C root that
  ## is prepared while its own pass runs. ``cBuildManifest`` is then the path
  ## that pass will write, so it need not exist yet.
  if cBuildManifest.len == 0 and nimcacheDir.hasIncrementalCArtifacts and
      incrementalCRoot:
    let
      statePath = cBuildStatePath(nimcacheDir)
      backendDir = incrementalBackendDir(nimcacheDir)
    # A previous root pass redirects metadata lookups to its producer. Read
    # this pass's own metadata instead.
    if fileExists(statePath):
      removeFile(statePath)
    let
      routines = publicRoutineSymbols(nimcacheDir, sourceRoot, exportConfig, mainSource)
      hooks = nativeHookSymbols(nimcacheDir, sourceRoot)
      opaqueExports =
        nativeOpaqueExports(nimcacheDir, sourceRoot, mainSource, exportConfig, includeShared = true)
      thunks = writeCBackendRoot(cRootSource, mainSource, routines, hooks, opaqueExports)
    writeFile(statePath, (%*{
      "backend": "ic",
      "thunks": thunks,
      "mainSource": normalizedAbsolutePath(mainSource),
      "rootSource": normalizedAbsolutePath(cRootSource),
      "semanticBackendDir": backendDir,
      "semanticDir": incrementalSemanticDir(nimcacheDir, backendDir),
    }).pretty)
    result = ncbIncremental
  elif cBuildManifest.len == 0 and nimcacheDir.hasIncrementalCArtifacts:
    if exportConfig.opaqueTypes.len > 0 or exportConfig.hasSubclassableTypes:
      fail("opaque and subclassable native exports currently require the normal C backend")
    let
      statePath = cBuildStatePath(nimcacheDir)
      routines = publicRoutineSymbols(nimcacheDir, sourceRoot, exportConfig, mainSource)
    var hasRaisingRoutines = false
    for routine in routines:
      if routine.iteratorRoutine:
        fail("native iterator exports currently require the normal C backend: " &
          routine.nifSymbol)
      if routine.mayRaise:
        hasRaisingRoutines = true
    if hasRaisingRoutines:
      let
        hooks = nativeHookSymbols(nimcacheDir, sourceRoot)
        thunks = writeCBackendRoot(cRootSource, mainSource, routines, hooks, [])
        backendDir = incrementalBackendDir(nimcacheDir)
      writeFile(statePath, (%*{
        "backend": "ic",
        "thunks": thunks,
        "mainSource": normalizedAbsolutePath(mainSource),
        "rootSource": normalizedAbsolutePath(cRootSource),
        "semanticBackendDir": backendDir,
        "semanticDir": incrementalSemanticDir(nimcacheDir, backendDir),
      }).pretty)
    else:
      discard rootPublicRoutines(nimcacheDir, sourceRoot, mainSource, exportConfig)
      if fileExists(statePath):
        removeFile(statePath)
      if fileExists(cRootSource):
        removeFile(cRootSource)
    result = ncbIncremental
  else:
    if cLibPath.len > 0 and cBuildManifest.len == 0:
      fail("a C library path requires the C build manifest path")
    let manifest =
      if cLibPath.len > 0: normalizedAbsolutePath(cBuildManifest)
      else: findCBuildManifest(nimcacheDir, cBuildManifest)
    let recordedLibPath = cBuildState(nimcacheDir).getOrDefault("libPath").getStr
    let compilerLibPath =
      if cLibPath.len > 0: normalizedAbsolutePath(cLibPath)
      else: compilerCLibPath(manifest)
    writeFile(cBuildStatePath(nimcacheDir), (%*{
      "manifest": manifest,
      "projectPath": normalizedAbsolutePath(mainSource).parentDir,
      "libPath": (if compilerLibPath.len > 0: compilerLibPath else: recordedLibPath),
    }).pretty)
    let
      routines = publicRoutineSymbols(nimcacheDir, sourceRoot, exportConfig, mainSource)
      hooks = nativeHookSymbols(nimcacheDir, sourceRoot)
      opaqueExports =
        nativeOpaqueExports(nimcacheDir, sourceRoot, mainSource, exportConfig, includeShared = true)
    let thunks =
      writeCBackendRoot(cRootSource, mainSource, routines, hooks, opaqueExports)
    let state = %*{
      "manifest": manifest,
      "projectPath": normalizedAbsolutePath(cRootSource).parentDir,
      "libPath": (if compilerLibPath.len > 0: compilerLibPath else: recordedLibPath),
      "thunks": thunks,
      "mainSource": normalizedAbsolutePath(mainSource),
    }
    writeFile(cBuildStatePath(nimcacheDir), state.pretty)
    result = ncbC

proc nativeExportSymbols*(
    nimcacheDir, sourceRoot: string, exportConfig = NativeExportConfig()
): seq[NativeExportSymbol] =
  ## Resolves the selected routine and ownership-hook names after codegen.
  var symbols = publicRoutineSymbols(nimcacheDir, sourceRoot, exportConfig,
    cBuildState(nimcacheDir).getOrDefault("mainSource").getStr)
  for hook in nativeHookSymbols(nimcacheDir, sourceRoot):
    if not hook.forbidden:
      symbols.add NativeExportSymbol(
        sourcePath: hook.sourcePath, nifSymbol: hook.nifSymbol
      )
  result = resolveNativeSymbols(nimcacheDir, symbols)
  let exceptionBridge = nativeExceptionBridgeSymbol(nimcacheDir)
  if exceptionBridge.len > 0:
    result.add NativeExportSymbol(cSymbol: exceptionBridge)
  if exportConfig.opaqueTypes.len == 0 and not exportConfig.hasSubclassableTypes:
    return
  let mainSource = cBuildState(nimcacheDir).getOrDefault("mainSource").getStr
  let definitions = cBackendSymbols(nimcacheDir)
  for opaque in nativeOpaqueExports(nimcacheDir, sourceRoot, mainSource, exportConfig, includeShared = true):
    var suffixes = if opaque.subclassable:
                     @["RefAbi", "Size", "Alignment", "PayloadSize", "PayloadAlignment", "TypeInfo", "VTableOffset"]
                   elif opaque.hookPrefix & "IsInstance" in definitions:
                     @["RefAbi", "Size", "Alignment", "IsInstance"]
                   elif opaque.hookPrefix & "RefAbi" in definitions:
                     @["RefAbi", "Size", "Alignment"]
                   elif opaque.hookPrefix & "HandleAbi" in definitions:
                     @["HandleAbi", "DestroyHandle", "CopyHandle", "Size", "Alignment"]
                   else:
                     @["Destroy", "Copy", "Size", "Alignment"]
    if opaque.standIn:
      suffixes.add ["BasePayloadSize", "DestroyPayload"]
      for field in opaque.fieldNames:
        suffixes.add ["FieldOffset_" & field, "FieldSize_" & field]
    for suffix in suffixes:
      let name = opaque.hookPrefix & suffix
      if name notin definitions:
        fail("missing opaque ownership thunk: " & name)
      result.add NativeExportSymbol(sourcePath: opaque.sourcePath, cSymbol: name)

proc writeDarwinExportList*(
    path, initSymbol: string, symbols: openArray[NativeExportSymbol]
) =
  ## Writes an ld ``-exported_symbols_list`` with a unique runtime initializer.
  var names: seq[string]
  for symbol in symbols:
    if symbol.cSymbol != initSymbol:
      names.add "_" & symbol.cSymbol
  names.sort()
  var uniqueNames = @["_" & initSymbol]
  for name in names:
    if uniqueNames[^1] != name:
      uniqueNames.add name
  writeFile(path, uniqueNames.join("\n") & "\n")

proc writeElfVersionScript*(
    path, initSymbol: string, symbols: openArray[NativeExportSymbol]
) =
  ## Writes a GNU ld version script containing only the selected native API.
  var names: seq[string]
  for symbol in symbols:
    if symbol.cSymbol != initSymbol:
      names.add symbol.cSymbol
  names.sort()
  var lines = @["{", "  global:", "    " & initSymbol & ";"]
  var previous = ""
  for name in names:
    if name != previous:
      lines.add "    " & name & ";"
      previous = name
  lines.add "  local:"
  lines.add "    *;"
  lines.add "};"
  writeFile(path, lines.join("\n") & "\n")

proc writeWindowsModuleDefinition*(
    path, libraryName, initSymbol: string, symbols: openArray[NativeExportSymbol]
) =
  ## Writes a PE/COFF module-definition file with a unique runtime initializer.
  var names: seq[string]
  for symbol in symbols:
    if symbol.cSymbol != initSymbol:
      names.add symbol.cSymbol
  names.sort()
  var lines = @["LIBRARY " & libraryName.extractFilename, "EXPORTS"]
  lines.add "  " & initSymbol & "=NimMain"
  var previous = ""
  for name in names:
    if name != previous:
      lines.add "  " & name
      previous = name
  writeFile(path, lines.join("\n") & "\n")

proc writeNativeExportList*(
    path, initSymbol: string, symbols: openArray[NativeExportSymbol]
) =
  ## Writes the host linker's export-control file.
  when defined(macosx):
    writeDarwinExportList(path, initSymbol, symbols)
  elif defined(linux) or defined(freebsd):
    writeElfVersionScript(path, initSymbol, symbols)
  elif defined(windows):
    writeWindowsModuleDefinition(
      path, path.splitFile.name & ".dll", initSymbol, symbols
    )
  else:
    fail("native dynamic libraries are unsupported on " & hostOS)

func readU32(data: string, offset: int): uint32 =
  if offset < 0 or offset + 4 > data.len:
    fail("truncated native object")
  result =
    uint32(byte(data[offset])) or uint32(byte(data[offset + 1])) shl 8 or
    uint32(byte(data[offset + 2])) shl 16 or uint32(byte(data[offset + 3])) shl 24

func readU16(data: string, offset: int): uint16 =
  if offset < 0 or offset + 2 > data.len:
    fail("truncated native object")
  result = uint16(byte(data[offset])) or uint16(byte(data[offset + 1])) shl 8

func readU64(data: string, offset: int): uint64 =
  if offset < 0 or offset + 8 > data.len:
    fail("truncated native object")
  for index in 0 ..< 8:
    result = result or uint64(byte(data[offset + index])) shl (index * 8)

func checkedInt(value: uint64, path: string): int =
  if value > uint64(high(int)):
    fail("ELF offset exceeds host address space in " & path)
  result = int(value)

func rangeFits(offset, size, limit: int): bool =
  offset >= 0 and size >= 0 and offset <= limit and size <= limit - offset

proc objectString(data: string, offset, limit: int): string =
  if offset < 0 or offset >= limit or limit > data.len:
    return
  var index = offset
  while index < limit and data[index] != '\0':
    result.add data[index]
    inc index

proc patchMachOObject(
    path: string, symbols: HashSet[string], found: var HashSet[string]
): bool =
  var data = readFile(path)
  if data.len < machHeader64Size or data.readU32(0) != machMagic64:
    return false
  result = true

  let commandCount = int(data.readU32(16))
  var commandOffset = machHeader64Size
  var symtabOffset = -1
  var symbolCount = 0
  var stringOffset = -1
  var stringSize = 0
  for _ in 0 ..< commandCount:
    if commandOffset + 8 > data.len:
      fail("truncated Mach-O load commands in " & path)
    let
      command = data.readU32(commandOffset)
      commandSize = int(data.readU32(commandOffset + 4))
    if commandSize < 8 or commandOffset + commandSize > data.len:
      fail("invalid Mach-O load command in " & path)
    if command == loadCommandSymtab:
      if commandSize < 24:
        fail("invalid Mach-O symbol-table command in " & path)
      symtabOffset = int(data.readU32(commandOffset + 8))
      symbolCount = int(data.readU32(commandOffset + 12))
      stringOffset = int(data.readU32(commandOffset + 16))
      stringSize = int(data.readU32(commandOffset + 20))
    commandOffset += commandSize

  if symtabOffset < 0:
    return
  if symtabOffset + symbolCount * nlist64Size > data.len or stringOffset < 0 or
      stringOffset + stringSize > data.len:
    fail("invalid Mach-O symbol table in " & path)

  var changed = false
  for index in 0 ..< symbolCount:
    let
      entryOffset = symtabOffset + index * nlist64Size
      nameOffset = int(data.readU32(entryOffset))
      symbolName =
        data.objectString(stringOffset + nameOffset, stringOffset + stringSize)
      symbolType = uint8(data[entryOffset + 4])
      isDefinition = (symbolType and nTypeMask) != nTypeUndefined
    if symbolName in symbols and isDefinition:
      if (symbolType and nTypeExternal) == 0:
        fail("cannot promote local Mach-O symbol: " & symbolName)
      found.incl symbolName
      if (symbolType and nTypePrivateExternal) != 0:
        data[entryOffset + 4] = char(symbolType and not nTypePrivateExternal)
        changed = true
  if changed:
    writeFile(path, data)

proc patchElfObject(
    path: string, symbols: HashSet[string], found: var HashSet[string]
): bool =
  var data = readFile(path)
  if data.len < 4 or data[0] != '\x7f' or data[1] != 'E' or data[2] != 'L' or
      data[3] != 'F':
    return false
  result = true
  if data.len < elfHeader64Size:
    fail("truncated ELF object: " & path)
  if uint8(data[4]) != elfClass64:
    fail("only ELF64 objects can be promoted: " & path)
  if uint8(data[5]) != elfDataLittleEndian:
    fail("only little-endian ELF objects can be promoted: " & path)

  let
    sectionOffset = data.readU64(40).checkedInt(path)
    sectionEntrySize = int(data.readU16(58))
    sectionCount = int(data.readU16(60))
  if sectionEntrySize < elfSectionHeader64Size or sectionCount == 0 or
      not rangeFits(sectionOffset, sectionEntrySize * sectionCount, data.len):
    fail("invalid ELF section table in " & path)

  var changed = false
  for sectionIndex in 0 ..< sectionCount:
    let sectionHeader = sectionOffset + sectionIndex * sectionEntrySize
    let sectionType = data.readU32(sectionHeader + 4)
    if sectionType == elfSectionSymbolTable or sectionType == elfSectionDynamicSymbols:
      let
        symbolOffset = data.readU64(sectionHeader + 24).checkedInt(path)
        symbolSize = data.readU64(sectionHeader + 32).checkedInt(path)
        stringSectionIndex = int(data.readU32(sectionHeader + 40))
        symbolEntrySize = data.readU64(sectionHeader + 56).checkedInt(path)
      if stringSectionIndex < 0 or stringSectionIndex >= sectionCount or
          symbolEntrySize < elfSymbol64Size or
          not rangeFits(symbolOffset, symbolSize, data.len):
        fail("invalid ELF symbol table in " & path)

      let stringHeader = sectionOffset + stringSectionIndex * sectionEntrySize
      let
        stringOffset = data.readU64(stringHeader + 24).checkedInt(path)
        stringSize = data.readU64(stringHeader + 32).checkedInt(path)
      if not rangeFits(stringOffset, stringSize, data.len):
        fail("invalid ELF string table in " & path)

      let symbolCount = symbolSize div symbolEntrySize
      for symbolIndex in 0 ..< symbolCount:
        let entryOffset = symbolOffset + symbolIndex * symbolEntrySize
        if not rangeFits(entryOffset, elfSymbol64Size, data.len):
          fail("truncated ELF symbol table in " & path)
        let
          nameOffset = int(data.readU32(entryOffset))
          symbolName =
            data.objectString(stringOffset + nameOffset, stringOffset + stringSize)
          symbolInfo = uint8(data[entryOffset + 4])
          symbolOther = uint8(data[entryOffset + 5])
          symbolSection = data.readU16(entryOffset + 6)
          binding = symbolInfo shr 4
        if symbolName in symbols:
          if symbolSection != elfUndefinedSection:
            if binding != elfBindingGlobal and binding != elfBindingWeak:
              fail("cannot promote local ELF symbol: " & symbolName)
            found.incl symbolName
          if binding == elfBindingGlobal or binding == elfBindingWeak:
            if (symbolOther and elfVisibilityMask) != 0:
              data[entryOffset + 5] = char(symbolOther and not elfVisibilityMask)
              changed = true
  if changed:
    writeFile(path, data)

proc runProcess(command: string, arguments: openArray[string], workingDir = "") =
  var process = startProcess(
    command,
    workingDir = workingDir,
    args = @arguments,
    options = {poUsePath, poStdErrToStdOut},
  )
  let output = process.outputStream.readAll()
  let exitCode = process.waitForExit()
  process.close()
  if exitCode != 0:
    fail(command & " failed with exit code " & $exitCode & ":\n" & output)

proc recordedCCompileCommand(path: string): seq[string] =
  const marker = "/* Command for C compiler:"
  let
    content = readFile(path)
    markerPosition = content.find(marker)
  if markerPosition < 0:
    fail("generated C source has no recorded compiler command: " & path)
  let
    commandStart = markerPosition + marker.len
    commandEnd = content.find(" */", commandStart)
  if commandEnd < 0:
    fail("generated C source has an incomplete compiler command: " & path)
  let commandText = content[commandStart ..< commandEnd].strip()
  if commandText.startsWith("assembled by the link stage"):
    # The incremental backend intentionally leaves the command assembly to
    # Nim's link stage. The actual per-module passC directives are in the
    # adjacent ``.cflags`` sidecar, so this comment is a sentinel rather than
    # an executable command.
    return
  result = parseCmdLine(commandText)
  if result.len < 2:
    fail("generated C source has an invalid compiler command: " & path)

proc recordedCCompileFlags(path: string): seq[string] =
  let flagsPath = path & ".cflags"
  if not fileExists(flagsPath):
    return
  for line in lines(flagsPath):
    let separator = line.find('\t')
    if separator < 0:
      continue
    let directive = line[0 ..< separator]
    if directive in ["passc", "localpassc"] and separator + 1 < line.len:
      result.add parseCmdLine(line[separator + 1 ..^ 1])

proc incrementalCCompileCommand(nimcacheDir, source: string): seq[string] =
  ## Reconstruct the small part of Nim's C command that the IC link stage
  ## normally assembles. ``ic_build_args.txt`` is emitted with every IC
  ## build and gives us the compiler's search paths; the sidecar supplies
  ## module-specific ``passC`` directives that are not present in the C
  ## placeholder comment.
  let buildArgsPath = nimcacheDir / "ic_build_args.txt"
  if not fileExists(buildArgsPath):
    fail("incremental C source has no build arguments: " & buildArgsPath)

  var includePaths: seq[string]
  for line in lines(buildArgsPath):
    let argument = line.strip()
    if argument.startsWith("--path:"):
      let includePath = argument["--path:".len ..^ 1]
      if includePath.len > 0 and dirExists(includePath) and
          includePath notin includePaths:
        includePaths.add includePath
  if includePaths.len == 0:
    fail("incremental C source has no compiler search paths: " & buildArgsPath)

  result = @["cc", "-c", "-w", "-fno-strict-aliasing", "-fPIC", "-pthread"]
  result.add recordedCCompileFlags(source)
  for includePath in includePaths:
    result.add "-I" & normalizedAbsolutePath(includePath)
  result.add [
    "-o", normalizedAbsolutePath(source & ".o"), normalizedAbsolutePath(source)
  ]

proc compileElfPicObjects*(nimcacheDir: string) =
  ## Recompiles generated C using Nim's recorded per-file flags plus ``-fPIC``.
  ##
  ## Normal C-backend files carry an exact compiler command in their header.
  ## Incremental-backend files instead say that the command is assembled by
  ## Nim's link stage; for those, reconstruct the command from the IC build
  ## arguments and the module's ``.cflags`` sidecar.
  var sources: seq[string]
  for path in walkFiles(incrementalBackendDir(nimcacheDir) / "*.c"):
    sources.add path
  sources.sort()
  if sources.len == 0:
    fail("incremental backend emitted no C sources in " & nimcacheDir)

  for source in sources:
    if getFileSize(source) == 0:
      continue
    let recordedCommand = recordedCCompileCommand(source)
    if recordedCommand.len == 0:
      let command = incrementalCCompileCommand(nimcacheDir, source)
      runProcess(command[0], command[1 ..^ 1])
    else:
      var arguments = recordedCommand[1 ..^ 1]
      arguments.add "-fPIC"
      runProcess(recordedCommand[0], arguments)

proc promoteMachOArchive*(
    inputPath, outputPath: string, symbols: openArray[NativeExportSymbol]
) =
  ## Clears ``N_PEXT`` for selected definitions and writes a new archive.
  let
    input = normalizedAbsolutePath(inputPath)
    output = normalizedAbsolutePath(outputPath)
    temporary = createTempDir("binny-native-dynlib-", "")
  defer:
    removeDir(temporary)

  runProcess("ar", ["-x", input], temporary)

  var requested = initHashSet[string]()
  for symbol in symbols:
    requested.incl "_" & symbol.cSymbol
  var found = initHashSet[string]()
  var members: seq[string]
  for path in walkFiles(temporary / "*"):
    if patchMachOObject(path, requested, found):
      members.add path
  members.sort()
  if members.len == 0:
    fail("static archive contains no members: " & input)

  var missing: seq[string]
  for symbol in requested:
    if symbol notin found:
      missing.add symbol
  if missing.len > 0:
    missing.sort()
    fail("archive has no promotable definitions for:\n  " & missing.join("\n  "))

  createDir(output.parentDir)
  if fileExists(output):
    removeFile(output)
  var arguments = @["-rcs", output]
  arguments.add members
  runProcess("ar", arguments)

proc promoteElfArchive*(
    inputPath, outputPath: string, symbols: openArray[NativeExportSymbol]
) =
  ## Gives selected ELF definitions and references default visibility.
  let
    input = normalizedAbsolutePath(inputPath)
    output = normalizedAbsolutePath(outputPath)
    temporary = createTempDir("binny-native-dynlib-", "")
  defer:
    removeDir(temporary)

  runProcess("ar", ["-x", input], temporary)

  var requested = initHashSet[string]()
  for symbol in symbols:
    requested.incl symbol.cSymbol
  var found = initHashSet[string]()
  var members: seq[string]
  for path in walkFiles(temporary / "*"):
    if patchElfObject(path, requested, found):
      members.add path
  members.sort()
  if members.len == 0:
    fail("static archive contains no ELF members: " & input)

  var missing: seq[string]
  for symbol in requested:
    if symbol notin found:
      missing.add symbol
  if missing.len > 0:
    missing.sort()
    fail("archive has no promotable definitions for:\n  " & missing.join("\n  "))

  createDir(output.parentDir)
  if fileExists(output):
    removeFile(output)
  var arguments = @["-rcs", output]
  arguments.add members
  runProcess("ar", arguments)

proc promoteCoffArchive*(
    inputPath, outputPath: string, symbols: openArray[NativeExportSymbol]
) =
  ## COFF external definitions need no visibility rewrite; preserve the archive.
  ## The final PE export check validates the selected symbols after linking.
  discard symbols
  let
    input = normalizedAbsolutePath(inputPath)
    output = normalizedAbsolutePath(outputPath)
  createDir(output.parentDir)
  if fileExists(output):
    removeFile(output)
  copyFile(input, output)

proc promoteNativeArchive*(
    inputPath, outputPath: string, symbols: openArray[NativeExportSymbol]
) =
  ## Promotes selected definitions using the host object format.
  when defined(macosx):
    promoteMachOArchive(inputPath, outputPath, symbols)
  elif defined(linux) or defined(freebsd):
    promoteElfArchive(inputPath, outputPath, symbols)
  elif defined(windows):
    promoteCoffArchive(inputPath, outputPath, symbols)
  else:
    fail("native dynamic libraries are unsupported on " & hostOS)

proc linkMachODylib*(
    archivePath, outputPath, exportListPath, initSymbol: string,
    installName = "",
    linkerArgs: openArray[string] = [],
) =
  ## Links every member of a promoted archive into a symbol-filtered dylib.
  let dylibName =
    if installName.len > 0:
      installName
    else:
      "@rpath/" & outputPath.extractFilename
  let runtimeDir = createTempDir("binny-native-runtime-", "")
  defer:
    removeDir(runtimeDir)
  let
    runtimeSource = runtimeDir / "runtime.c"
    runtimeObject = runtimeDir / "runtime.o"
  writeFile(runtimeSource, "int cmdCount;\nchar **cmdLine;\n")
  runProcess("clang", ["-c", "-fPIC", runtimeSource, "-o", runtimeObject])
  createDir(outputPath.parentDir)
  var arguments =
    @[
      "-dynamiclib",
      "-Wl,-force_load," & normalizedAbsolutePath(archivePath),
      runtimeObject,
      "-Wl,-alias,_NimMain,_" & initSymbol,
      "-Wl,-exported_symbols_list," & normalizedAbsolutePath(exportListPath),
      "-Wl,-install_name," & dylibName,
    ]
  arguments.add linkerArgs
  arguments.add ["-o", normalizedAbsolutePath(outputPath)]
  runProcess("clang", arguments)

proc linkElfSharedLibrary*(
    archivePath, outputPath, exportListPath, initSymbol: string,
    soname = "",
    linkerArgs: openArray[string] = [],
) =
  ## Links every archive member into a version-script-filtered ELF shared object.
  let libraryName = if soname.len > 0: soname else: outputPath.extractFilename
  createDir(outputPath.parentDir)
  let
    temporary = createTempDir("binny-native-runtime-", "")
    runtimeScript = temporary / "runtime.ld"
  defer:
    removeDir(temporary)
  writeFile(
    runtimeScript,
    """SECTIONS
{
  .binny_runtime (NOLOAD) :
  {
    PROVIDE(cmdCount = .);
    LONG(0);
    . = ALIGN(8);
    PROVIDE(cmdLine = .);
    QUAD(0);
  }
}
INSERT AFTER .bss;
""",
  )
  # Nim emits direct references for hidden definitions. Keep those references
  # locally bound after promoting the selected definitions to default visibility.
  var arguments =
    @[
      "-shared",
      "-Wl,-z,defs",
      "-Wl,-Bsymbolic",
      "-Wl,--whole-archive",
      normalizedAbsolutePath(archivePath),
      "-Wl,--no-whole-archive",
      "-Wl,--defsym=" & initSymbol & "=NimMain",
      "-Wl,--version-script," & normalizedAbsolutePath(exportListPath),
      "-Wl,-T," & normalizedAbsolutePath(runtimeScript),
      "-Wl,-soname," & libraryName,
      "-pthread",
      "-ldl",
      "-lm",
    ]
  arguments.add linkerArgs
  arguments.add ["-o", normalizedAbsolutePath(outputPath)]
  runProcess("cc", arguments)

proc linkWindowsDll*(
    archivePath, outputPath, exportListPath, initSymbol: string,
    linkerArgs: openArray[string] = [],
) =
  ## Links every archive member into a module-definition-filtered PE DLL.
  discard initSymbol
  let temporary = createTempDir("binny-native-runtime-", "")
  defer:
    removeDir(temporary)
  let
    runtimeSource = temporary / "runtime.c"
    runtimeObject = temporary / "runtime.o"
    exportDefinition = temporary / "native_exports.def"
  writeFile(runtimeSource, "int cmdCount;\nchar **cmdLine;\n")
  runProcess("gcc", ["-c", runtimeSource, "-o", runtimeObject])
  # GNU ld recognizes PE module-definition files by their ``.def`` suffix.
  # The public export-list path intentionally uses ``.exports`` on every
  # platform, so give the Windows linker a temporary DEF-named copy.
  copyFile(normalizedAbsolutePath(exportListPath), exportDefinition)
  createDir(outputPath.parentDir)
  var arguments =
    @[
      "-shared",
      "-Wl,--whole-archive",
      normalizedAbsolutePath(archivePath),
      "-Wl,--no-whole-archive",
      runtimeObject,
      exportDefinition,
    ]
  arguments.add linkerArgs
  arguments.add ["-o", normalizedAbsolutePath(outputPath)]
  runProcess("gcc", arguments)

proc linkNativeDynlib*(
    archivePath, outputPath, exportListPath, initSymbol: string,
    libraryName = "",
    linkerArgs: openArray[string] = [],
) =
  ## Links a filtered native dynamic library using the host linker.
  when defined(macosx):
    linkMachODylib(
      archivePath, outputPath, exportListPath, initSymbol, libraryName, linkerArgs
    )
  elif defined(linux) or defined(freebsd):
    linkElfSharedLibrary(
      archivePath, outputPath, exportListPath, initSymbol, libraryName, linkerArgs
    )
  elif defined(windows):
    linkWindowsDll(archivePath, outputPath, exportListPath, initSymbol, linkerArgs)
  else:
    fail("native dynamic libraries are unsupported on " & hostOS)
