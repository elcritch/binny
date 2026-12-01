## Configures which public Nim procedures become native dynamic-library exports.

import std/[json, options, os, strutils]

type
  NativeExportConfigError* = object of ValueError

  NativeProcSelector* = object
    ## A source-relative public procedure selector.
    ##
    ## ``source`` and ``name`` accept ``*`` as a zero-or-more-character glob.
    ## An empty ``source`` matches every source file. Prefix dependency paths
    ## with ``$pkg/`` to resolve them against compiler import roots.
    source*: string
    name*: string
    typeArgs*: seq[string] ## Optional exact concrete generic arguments.
      ## Named types use ``source.nim:Type`` relative to the producer source
      ## root, or ``$pkg/source.nim:Type`` for a compiler import root.
    paramTypes*: Option[seq[string]]
      ## Optional exact formal parameter types.
      ## Uses the same spelling as ``typeArgs``. An empty list selects zero
      ## parameters. An absent list leaves parameter types unrestricted.

  NativeTypeImport* = object
    ## Reuses a type declared by an imported Nim module. ``name`` is the
    ## unqualified ABI type name, or ``*`` for public types owned by ``source``.
    ## ``module`` is the consumer's Nim import path.
    name*: string
    module*: string
    source*: string ## Optional producer or ``$pkg/`` ownership selector, with ``*`` globs.
    ## Re-exports the imported type from generated bindings unless disabled.
    exported*: bool
    subclassable*: bool ## Share an inheritable RootRef declaration across images.
    ## Generate a stand-in declaration module instead of importing ``module``.
    ## Implies ``subclassable``; consumers never compile the producer module.
    standIn*: bool
    ## Added by Binny for a public descendant; skipped if nothing uses it.
    inferred*: bool

  NativeOpaqueType* = object
    ## Exports a named type with private ABI-compatible storage, not its fields.
    name*: string
    source*: string ## Optional source-relative ownership selector, with ``*`` globs.
    ## Added by Binny for a public descendant; skipped if nothing uses it.
    inferred*: bool

  NativeDefaultImport* = object
    ## Allows a public constant or routine used in a default to be referenced
    ## from a client-safe module. Selects its original source and Nim name,
    ## or ``*`` for all public constants and routines declared there.
    name*, source*, module*: string

  NativeBindingModule* = object
    ## Output import path and producer-relative modules whose public interfaces it mirrors.
    path*: string
    sources*: seq[string]
    clientSources*: seq[string] ## Source files included in this generated facade.

  NativeDeclarationSelector* = object
    ## Excludes a registered declaration from projection. An empty
    ## bindingModule applies across the generated public interfaces.
    name*, source*, bindingModule*: string

  NativeReturnTypeSelector* = object
    ## Named return type to omit from broad routine selections, including
    ## instances of a generic type. ``source`` accepts the usual source globs.
    name*, source*: string

  NativeExportConfig* = object
    bindingModules*: seq[NativeBindingModule]
    excludeDeclarations*: seq[NativeDeclarationSelector]
    ## When non-empty, only matching public procedures become exports.
    includeProcs*: seq[NativeProcSelector]
    ## Ordinary exported Nim templates to project through their public facades.
    includeTemplates*: seq[NativeProcSelector]
    ## Ordinary exported inline Nim iterators to project through their public facades.
    includeIterators*: seq[NativeProcSelector]
    ## Public procedures removed from the native export surface.
    excludeProcs*: seq[NativeProcSelector]
    excludeReturnTypes*: seq[NativeReturnTypeSelector]
      ## Skip matching return types for name globs without signature filters.
      ## Explicit routine selections report an exclusion error.
    ## Raise an error when an inclusion or exclusion matches no public procedure.
    requireMatches*: bool
    ## Types that generated bindings should import instead of redeclaring.
    typeImports*: seq[NativeTypeImport]
    defaultImports*: seq[NativeDefaultImport]
    ## Types whose implementation fields stay inside the producer.
    opaqueTypes*: seq[NativeOpaqueType]
    ## Reject selected procedures whose resolved exception effects are non-empty
    ## or unknown. Enabled by ``-d:features.binny.forbidExceptions`` by default.
    forbidExceptions*: bool

const defaultForbidExceptions* = defined(features.binny.forbidExceptions)

proc fail(message: string) {.noinline, noreturn.} =
  raise newException(NativeExportConfigError, message)

func excludeProc*(
    name: string, source = "", typeArgs: seq[string] = @[],
    paramTypes = none(seq[string]),
): NativeProcSelector =
  ## Selects procedures to exclude by source-relative path and Nim name.
  ## Write quoted names without backticks, for example ``foo=`` or ``for``.
  NativeProcSelector(
    source: source.replace('\\', '/'), name: name, typeArgs: typeArgs, paramTypes: paramTypes
  )

func includeProc*(
    name: string, source = "", typeArgs: seq[string] = @[],
    paramTypes = none(seq[string]),
): NativeProcSelector =
  ## Selects a public procedure to include by source-relative path and Nim name.
  ## Write quoted names without backticks, for example ``foo=`` or ``for``.
  NativeProcSelector(
    source: source.replace('\\', '/'), name: name, typeArgs: typeArgs, paramTypes: paramTypes
  )

func includeTemplate*(name: string, source = ""): NativeProcSelector =
  ## Selects ordinary exported templates by declaring source and Nim name.
  includeProc(name, source)

func includeIterator*(name: string, source = ""): NativeProcSelector =
  ## Selects ordinary exported inline iterators by declaring source and Nim name.
  includeProc(name, source)

func moduleFromSource*(source: string): string =
  ## Infers a Nim import path from a ``$pkg/`` or plain relative source
  ## selector. Returns "" when the selector has globs or parent segments.
  var path = source.replace('\\', '/')
  if path.startsWith("$pkg/"):
    path = path["$pkg/".len .. ^1]
  if not path.endsWith(".nim") or '*' in path or path.startsWith("/") or
      path.startsWith("../") or "/../" in path:
    return ""
  path[0 ..< path.len - ".nim".len]

func importType*(name, module: string, exported = true, source = "",
    subclassable = false, standIn = false): NativeTypeImport =
  ## Selects a generated type to reuse from an imported Nim module.
  ## Set ``exported`` to false to keep it private to the generated module.
  ## An empty ``module`` is inferred from ``source`` for exact type names.
  ## A ``*`` selection requires both ``module`` and ``source``.
  NativeTypeImport(
    name: name,
    module: (if module.len > 0 or name == "*": module
             else: moduleFromSource(source)).replace('\\', '/'),
    exported: exported, source: source.replace('\\', '/'),
    subclassable: subclassable or standIn, standIn: standIn,
  )

func opaqueType*(name: string, source = ""): NativeOpaqueType =
  ## Selects one public record or record reference for opaque native export.
  ## Ambiguous names require a source selector; imported types cannot be opaque.
  NativeOpaqueType(name: name, source: source.replace('\\', '/'))

func importDefault*(name, source, module: string): NativeDefaultImport =
  ## Allows a default expression to reference this symbol from a client module.
  NativeDefaultImport(
    name: name, source: source.replace('\\', '/'), module: module.replace('\\', '/')
  )

func excludeDeclaration*(name: string, source = "", bindingModule = ""):
    NativeDeclarationSelector =
  ## Selects an automatic declaration by its source-relative name and facade.
  NativeDeclarationSelector(
    name: name, source: source.replace('\\', '/'), bindingModule: bindingModule
  )

func excludeReturnType*(name: string, source = ""): NativeReturnTypeSelector =
  ## Excludes a named return type (all instances when generic) from name globs.
  NativeReturnTypeSelector(name: name, source: source.replace('\\', '/'))

proc validateSelector(selector: NativeProcSelector, description: string) =
  if selector.name.len == 0:
    fail(description & " has an empty procedure name")
  if '`' in selector.name:
    fail(description & " names must omit backticks: " & selector.name)
  if selector.source.isAbsolute:
    fail(description & " source must be relative: " & selector.source)
  for argument in selector.typeArgs:
    if argument.len == 0:
      fail(description & " has an empty generic argument")
  if selector.paramTypes.isSome:
    for typ in selector.paramTypes.get:
      if typ.len == 0:
        fail(description & " has an empty parameter type")

proc validateTypeImport(typeImport: NativeTypeImport, description: string) =
  if typeImport.name.len == 0:
    fail(description & " has an empty type name")
  if '`' in typeImport.name or '.' in typeImport.name or '/' in typeImport.name:
    fail(description & " names must be unqualified and omit backticks: " & typeImport.name)
  if '*' in typeImport.name and typeImport.name != "*":
    fail(description & " name must be exact or *: " & typeImport.name)
  if typeImport.name == "*":
    if typeImport.source.len == 0 or typeImport.module.len == 0:
      fail(description & " module glob requires a module and declaring source")
    if typeImport.standIn or typeImport.subclassable:
      fail(description & " module glob cannot select stand-in or subclassable types")
  if typeImport.module.len == 0 and not typeImport.standIn:
    fail(description & " has an empty module name; give a module or a .nim source it can be inferred from")
  if typeImport.standIn and typeImport.source.len == 0:
    fail(description & " stand-in requires its declaring source")
  if typeImport.module.isAbsolute:
    fail(description & " module must be relative: " & typeImport.module)
  if typeImport.source.isAbsolute:
    fail(description & " source must be relative: " & typeImport.source)
  for character in typeImport.module:
    if character notin {
      'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_', '/', '.', '-'
    }:
      fail(description & " module contains an invalid character: " & typeImport.module)

proc validateNativeExportConfig*(config: NativeExportConfig) =
  ## Validates selector spellings before applying an export configuration.
  var paths: seq[string]
  for header in config.bindingModules:
    for part in header.path.split('/'):
      if part.len == 0 or part[0] notin Letters or
          not part.allCharsInSet(IdentChars):
        fail("invalid binding module import path: " & header.path)
    let key = header.path.normalize
    if key in paths:
      fail("duplicate binding module: " & header.path)
    paths.add key
    if header.sources.len == 0:
      fail("binding module has no interface sources: " & header.path)
    for source in header.sources:
      if source.len == 0 or source.isAbsolute:
        fail("binding module source must be relative: " & source)
    var clientPaths: seq[string]
    for source in header.clientSources:
      if source.len == 0 or source.isAbsolute or not source.endsWith(".nim"):
        fail("client source must be a relative Nim filename: " & source)
      let normalized = normalizedPath(source)
      if normalized in clientPaths:
        fail("duplicate client source in " & header.path & ": " & source)
      clientPaths.add normalized
  for selector in config.excludeProcs:
    selector.validateSelector("native export exclusion")
  for selector in config.includeProcs:
    selector.validateSelector("native export inclusion")
  for selector in config.excludeReturnTypes:
    if selector.name.len == 0 or not selector.name.allCharsInSet(IdentChars) or
        selector.name[0] notin Letters + {'_'} or selector.source.isAbsolute:
      fail("invalid native return type exclusion: " & selector.name)
  for (kind, selectors) in [("template", config.includeTemplates), ("iterator", config.includeIterators)]:
    for selector in selectors:
      let description = "native " & kind & " inclusion"
      selector.validateSelector(description)
      if selector.typeArgs.len != 0 or selector.paramTypes.isSome:
        fail(description & " accepts only source and name")
  for selector in config.excludeDeclarations:
    validateSelector(includeProc(selector.name, selector.source), "native declaration exclusion")
    if selector.bindingModule.len > 0 and selector.bindingModule.normalize notin paths:
      fail("unknown binding module in native declaration exclusion: " & selector.bindingModule)
  for index, typeImport in config.typeImports:
    typeImport.validateTypeImport("native type import[" & $index & "]")
  for index, defaultImport in config.defaultImports:
    let description = "native default import[" & $index & "]"
    importType(defaultImport.name, defaultImport.module, source = defaultImport.source).
      validateTypeImport(description)
    if defaultImport.source.len == 0 or defaultImport.module.len == 0:
      fail(description & " requires a source and module")
  for opaque in config.opaqueTypes:
    if opaque.name.len == 0 or '`' in opaque.name or '*' in opaque.name or
        '.' in opaque.name or '/' in opaque.name or opaque.source.isAbsolute:
      fail("invalid native opaque type selector: " & opaque.name)

proc initNativeExportConfig*(
    excludeProcs: openArray[NativeProcSelector] = [],
    requireMatches = true,
    includeProcs: openArray[NativeProcSelector] = [],
    typeImports: openArray[NativeTypeImport] = [],
    opaqueTypes: openArray[NativeOpaqueType] = [],
    forbidExceptions = defaultForbidExceptions,
    bindingModules: openArray[NativeBindingModule] = [],
    defaultImports: openArray[NativeDefaultImport] = [],
    excludeDeclarations: openArray[NativeDeclarationSelector] = [],
    includeTemplates: openArray[NativeProcSelector] = [],
    includeIterators: openArray[NativeProcSelector] = [],
    excludeReturnTypes: openArray[NativeReturnTypeSelector] = [],
): NativeExportConfig =
  ## Creates a validated native export configuration.
  result.bindingModules = @bindingModules
  result.excludeDeclarations = @excludeDeclarations
  result.excludeProcs = @excludeProcs
  result.includeProcs = @includeProcs
  result.includeTemplates = @includeTemplates
  result.includeIterators = @includeIterators
  result.excludeReturnTypes = @excludeReturnTypes
  result.requireMatches = requireMatches
  result.typeImports = @typeImports
  result.defaultImports = @defaultImports
  result.opaqueTypes = @opaqueTypes
  result.forbidExceptions = forbidExceptions
  result.validateNativeExportConfig()

func globMatches(value, pattern: string): bool =
  var
    valueIndex = 0
    patternIndex = 0
    starIndex = -1
    starValueIndex = 0

  while valueIndex < value.len:
    if patternIndex < pattern.len and pattern[patternIndex] == value[valueIndex]:
      inc valueIndex
      inc patternIndex
    elif patternIndex < pattern.len and pattern[patternIndex] == '*':
      starIndex = patternIndex
      starValueIndex = valueIndex
      inc patternIndex
    elif starIndex >= 0:
      patternIndex = starIndex + 1
      inc starValueIndex
      valueIndex = starValueIndex
    else:
      return false

  while patternIndex < pattern.len and pattern[patternIndex] == '*':
    inc patternIndex
  result = patternIndex == pattern.len

func matches*(selector: NativeProcSelector, source, name: string): bool =
  ## Matches source and name. Signature filters are checked against BIF evidence.
  let sourceMatches =
    selector.source.len == 0 or
    globMatches(source.replace('\\', '/'), selector.source.replace('\\', '/'))
  result = sourceMatches and globMatches(name, selector.name)

proc requireObject(node: JsonNode, description: string) =
  if node.kind != JObject:
    fail(description & " must be a JSON object")

proc rejectUnknownFields(
    node: JsonNode, allowed: openArray[string], description: string
) =
  for key in node.keys:
    if key notin allowed:
      fail(description & " has an unknown field: " & key)

proc parseTypeList(node: JsonNode, description: string): seq[string] =
  if node.kind != JArray:
    fail(description & " must be an array of strings")
  for item in node:
    if item.kind != JString:
      fail(description & " must contain strings")
    result.add item.getStr

proc parseSelector(node: JsonNode, field: string, index: int): NativeProcSelector =
  let description = field & "[" & $index & "]"
  node.requireObject(description)
  if field in ["includeTemplates", "includeIterators"]:
    node.rejectUnknownFields(["source", "name"], description)
  else:
    node.rejectUnknownFields(["source", "name", "typeArgs", "paramTypes"], description)
  if not node.hasKey("name") or node["name"].kind != JString:
    fail(description & ".name must be a string")
  if node.hasKey("source") and node["source"].kind != JString:
    fail(description & ".source must be a string")
  result = NativeProcSelector(
    source:
      if node.hasKey("source"):
        node["source"].getStr.replace('\\', '/')
      else:
        "",
    name: node["name"].getStr,
  )
  if node.hasKey("typeArgs"):
    result.typeArgs = parseTypeList(node["typeArgs"], description & ".typeArgs")
  if node.hasKey("paramTypes"):
    result.paramTypes =
      some(parseTypeList(node["paramTypes"], description & ".paramTypes"))

proc parseSelectors(root: JsonNode, field: string): seq[NativeProcSelector] =
  if root.hasKey(field):
    let items = root[field]
    if items.kind != JArray:
      fail("native export config " & field & " must be an array")
    for item in items.items:
      result.add parseSelector(item, field, result.len)

proc parseTypeImport(node: JsonNode, index: int): NativeTypeImport =
  let description = "typeImports[" & $index & "]"
  node.requireObject(description)
  node.rejectUnknownFields(["name", "module", "export", "source", "subclassable", "standIn"], description)
  if not node.hasKey("name") or node["name"].kind != JString:
    fail(description & ".name must be a string")
  if node.hasKey("module") and node["module"].kind != JString:
    fail(description & ".module must be a string")
  var exported = true
  if node.hasKey("export"):
    if node["export"].kind != JBool:
      fail(description & ".export must be a boolean")
    exported = node["export"].getBool
  if node.hasKey("source") and node["source"].kind != JString:
    fail(description & ".source must be a string")
  if node.hasKey("subclassable") and node["subclassable"].kind != JBool:
    fail(description & ".subclassable must be a boolean")
  if node.hasKey("standIn") and node["standIn"].kind != JBool:
    fail(description & ".standIn must be a boolean")
  result = importType(node["name"].getStr, node.getOrDefault("module").getStr, exported,
    source = node.getOrDefault("source").getStr,
    subclassable = node.getOrDefault("subclassable").getBool,
    standIn = node.getOrDefault("standIn").getBool)
  result.validateTypeImport(description)

proc loadNativeExportConfig*(path: string): NativeExportConfig =
  ## Loads procedure selectors, imported/opaque types, and match policy from JSON.
  let root =
    try:
      parseFile(path)
    except CatchableError as error:
      fail("cannot load native export config " & path & ": " & error.msg)

  root.requireObject("native export config")
  root.rejectUnknownFields(
    ["includeProcs", "excludeProcs", "requireMatches", "typeImports", "opaqueTypes",
      "bindingModules", "defaultImports", "excludeDeclarations", "includeTemplates", "includeIterators", "clientSources",
      "excludeReturnTypes"],
    "native export config",
  )

  var requireMatches = true
  if root.hasKey("requireMatches"):
    if root["requireMatches"].kind != JBool:
      fail("native export config requireMatches must be a boolean")
    requireMatches = root["requireMatches"].getBool

  var declarationSelectors: seq[NativeDeclarationSelector]
  var returnTypeSelectors: seq[NativeReturnTypeSelector]
  if root.hasKey("excludeReturnTypes"):
    let items = root["excludeReturnTypes"]
    if items.kind != JArray:
      fail("native export config excludeReturnTypes must be an array")
    for item in items:
      let description = "excludeReturnTypes[" & $returnTypeSelectors.len & "]"
      item.requireObject(description)
      item.rejectUnknownFields(["name", "source"], description)
      if not item.hasKey("name") or item["name"].kind != JString:
        fail(description & ".name must be a string")
      if item.hasKey("source") and item["source"].kind != JString:
        fail(description & ".source must be a string")
      returnTypeSelectors.add excludeReturnType(
        item["name"].getStr, item.getOrDefault("source").getStr)
  if root.hasKey("excludeDeclarations"):
    let items = root["excludeDeclarations"]
    if items.kind != JArray:
      fail("native export config excludeDeclarations must be an array")
    for item in items:
      let description = "excludeDeclarations[" & $declarationSelectors.len & "]"
      item.requireObject(description)
      item.rejectUnknownFields(["name", "source", "bindingModule"], description)
      for key in ["name", "source", "bindingModule"]:
        if (item.hasKey(key) and item[key].kind != JString) or
            (key == "name" and not item.hasKey(key)):
          fail(description & "." & key & " must be a string")
      declarationSelectors.add excludeDeclaration(
        item["name"].getStr, item.getOrDefault("source").getStr,
        item.getOrDefault("bindingModule").getStr
      )

  var typeImports: seq[NativeTypeImport]
  if root.hasKey("typeImports"):
    let items = root["typeImports"]
    if items.kind != JArray:
      fail("native export config typeImports must be an array")
    for item in items.items:
      typeImports.add parseTypeImport(item, typeImports.len)

  var defaultImports: seq[NativeDefaultImport]
  if root.hasKey("defaultImports"):
    let items = root["defaultImports"]
    if items.kind != JArray:
      fail("native export config defaultImports must be an array")
    for item in items.items:
      let description = "defaultImports[" & $defaultImports.len & "]"
      item.requireObject(description)
      item.rejectUnknownFields(["name", "source", "module"], description)
      for key in ["name", "source", "module"]:
        if not item.hasKey(key) or item[key].kind != JString:
          fail(description & "." & key & " must be a string")
      defaultImports.add importDefault(
        item["name"].getStr, item["source"].getStr, item["module"].getStr
      )

  var opaqueTypes: seq[NativeOpaqueType]
  if root.hasKey("opaqueTypes"):
    if root["opaqueTypes"].kind != JArray:
      fail("opaqueTypes must be an array")
    for item in root["opaqueTypes"]:
      item.requireObject("opaqueTypes entry")
      item.rejectUnknownFields(["name", "source"], "opaqueTypes entry")
      if not item.hasKey("name") or item["name"].kind != JString or
          item.hasKey("source") and item["source"].kind != JString:
        fail("opaqueTypes entries require a name and optional source string")
      opaqueTypes.add opaqueType(
        item["name"].getStr, item.getOrDefault("source").getStr
      )

  var bindingModules: seq[NativeBindingModule]
  if root.hasKey("bindingModules"):
    let modules = root["bindingModules"]
    modules.requireObject("bindingModules")
    for path, sources in modules.pairs:
      if sources.kind != JArray:
        fail("bindingModules sources must be an array: " & path)
      var header = NativeBindingModule(path: path)
      for source in sources:
        if source.kind != JString:
          fail("bindingModules sources must be strings: " & path)
        header.sources.add source.getStr
      bindingModules.add header

  if root.hasKey("clientSources"):
    let clientSources = root["clientSources"]
    clientSources.requireObject("clientSources")
    for path, sources in clientSources.pairs:
      var index = -1
      for i, binding in bindingModules:
        if binding.path == path:
          index = i
          break
      if index < 0:
        fail("unknown binding module in clientSources: " & path)
      bindingModules[index].clientSources = parseTypeList(sources, "clientSources." & path)

  result = initNativeExportConfig(
    root.parseSelectors("excludeProcs"), requireMatches, root.parseSelectors("includeProcs"),
    typeImports, opaqueTypes,
    bindingModules = bindingModules, defaultImports = defaultImports,
    excludeDeclarations = declarationSelectors, includeTemplates = root.parseSelectors("includeTemplates"),
    includeIterators = root.parseSelectors("includeIterators"),
    excludeReturnTypes = returnTypeSelectors,
  )
