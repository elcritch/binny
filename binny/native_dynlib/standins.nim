## Generates stand-in declaration modules for subclassable producer references.
##
## A stand-in replaces a producer module for consumers. Nim's runtime type
## identity (the inheritance display `of` compares) hashes the type name, its
## module and package names, and the declaring file path, but not the fields.
## A stand-in therefore keeps the module file name and package, relocates its
## declarations to the producer path, mirrors exported fields at their producer
## offsets, and fills private storage with opaque bytes. Each type forwards
## destruction to the producer, which owns the private fields.
##
## Nim takes the package name from the nearest ``.nimble`` file, so each stand-in
## directory carries a marker named after the producer package. Generated
## modules import the stand-ins by relative path. Together these keep the type
## identities stable when the bindings move to another directory or machine.

import std/[algorithm, dynlib, os, sequtils, sets, strutils, tables]
import artifacts, model

type
  NativeStandInError* = object of ValueError

  StandInFile* = tuple[path, content: string]

  LayoutProbe = object
    library: LibHandle
    path: string

  Member = object
    name, typeExpression, default: string
    offset, size: int
    padding, aligned: bool

proc fail(message: string) {.noreturn.} =
  raise newException(NativeStandInError, message)

proc nimblePackageName*(path: string): string =
  ## Mirrors the compiler: the nearest ancestor ``.nimble`` file names the package.
  var directory = path.parentDir
  while directory.len > 0:
    for file in walkFiles(directory / "*.nimble"):
      return file.splitFile.name
    let parent = directory.parentDir
    if parent == directory: break
    directory = parent
  "unknown"

proc standInRoot*(outputPath: string): string =
  ## The directory that holds the stand-ins of the bindings at ``outputPath``.
  let output = absolutePath(outputPath)
  output.parentDir / (output.splitFile.name & "_standins")

proc relativeStandInImports*(content, outputPath, filePath: string): string =
  ## Rewrites absolute stand-in imports in ``content`` relative to ``filePath``,
  ## so the bindings still compile after they move.
  let root = standInRoot(outputPath).replace('\\', '/').escape
  let prefix = root[0 .. ^2] & "/"
  if prefix notin content:
    return content
  var relative = relativePath(standInRoot(outputPath),
    absolutePath(filePath).parentDir).replace('\\', '/')
  if not relative.startsWith("."):
    relative = "./" & relative
  content.replace(prefix, "\"" & relative & "/")

proc open(probe: var LayoutProbe, path: string) =
  probe.path = path
  probe.library = loadLib(path)
  if probe.library.isNil:
    fail("cannot load " & path & " to read stand-in layouts; build the library first")

proc close(probe: var LayoutProbe) =
  if not probe.library.isNil:
    unloadLib(probe.library)
    probe.library = nil

proc call(probe: LayoutProbe, symbol: string): int =
  ## Reads a constant layout probe. These functions need no Nim runtime state.
  let address = probe.library.symAddr(symbol.cstring)
  if address.isNil:
    fail("missing stand-in layout probe " & symbol & " in " & probe.path &
      "; rebuild the producer with this export configuration")
  cast[proc(): int {.nimcall.}](address)()

func symbolDisambiguator(symbol: string): string =
  let parts = symbol.split('.')
  if parts.len >= 3: parts[^2] else: ""

func symbolName(symbol: string): string =
  symbol.split('.')[0]

proc findType(api: NativeApi, symbol: string): int =
  result = -1
  if symbol.len == 0: return
  for index, typ in api.types:
    if typ.typeId == symbol or typ.nifSymbol == symbol or
        symbol in typ.equivalentTypeSymbols:
      return index

proc expressible(api: NativeApi, symbol: string, visiting: var HashSet[string]): bool =
  ## True when a stand-in can spell the type without the generated runtime,
  ## which itself imports the stand-ins.
  if builtinTypeId(symbol).len > 0 or simpleBuiltinType(symbol).len > 0:
    return true
  if symbol in visiting: return true
  let index = api.findType(symbol)
  if index < 0: return false
  let typ = api.types[index]
  # The import supplies a generic head. Its arguments still need visible types.
  if typ.imported and typ.kind != ntImportedGeneric: return true
  visiting.incl symbol
  case typ.kind
  of ntSequence, ntSet, ntPointer, ntRef, ntUncheckedArray:
    api.expressible(typ.elementTypeSymbol, visiting)
  of ntArray:
    api.expressible(typ.elementTypeSymbol, visiting) and
      (typ.indexTypeSymbol.len == 0 or api.expressible(typ.indexTypeSymbol, visiting))
  of ntRange:
    typ.name in ["Natural", "Positive"] or api.expressible(typ.elementTypeSymbol, visiting)
  of ntImportedGeneric:
    if typ.importModule.len == 0: return false
    for argument in typ.genericArguments:
      if not api.expressible(argument, visiting): return false
    true
  else:
    false

proc referencedModules(api: NativeApi, symbol: string, modules: var HashSet[string],
    visiting: var HashSet[string]) =
  if symbol in visiting: return
  visiting.incl symbol
  let index = api.findType(symbol)
  if index < 0: return
  let typ = api.types[index]
  if typ.importModule.len > 0:
    modules.incl typ.importModule
  if typ.imported and typ.kind != ntImportedGeneric: return
  for child in [typ.elementTypeSymbol, typ.indexTypeSymbol]:
    if child.len > 0: api.referencedModules(child, modules, visiting)
  for argument in typ.genericArguments:
    api.referencedModules(argument, modules, visiting)

func withoutQualifier(expression, alias: string): string =
  ## Drops ``alias.`` where it starts an identifier, for a module's own types.
  let prefix = alias & "."
  var index = 0
  while index < expression.len:
    if expression.continuesWith(prefix, index) and
        (index == 0 or expression[index - 1] notin IdentChars):
      index += prefix.len
    else:
      result.add expression[index]
      inc index

proc relocationMacro(): string =
  """
macro binnyDeclaredIn(file: static string; body: untyped): untyped =
  ## Attributes the declarations to the producer source. The declaring path is
  ## part of each object type's runtime identity, which `of` checks compare.
  proc relocate(node: NimNode) =
    node.setLineInfo(file, 1, 1)
    for child in node:
      relocate(child)
  relocate(body)
  body

"""

proc spellableDefault(api: NativeApi, expr: NativeDefault): bool =
  ## True when every type and routine in a default exists without the runtime,
  ## which imports the stand-in. Imported constants and calls are allowed.
  if expr.isNil: return false
  case expr.kind
  of ndCast, ndEnum, ndConstruct:
    var visiting: HashSet[string]
    if not api.expressible(expr.typeSymbol, visiting): return false
  of ndRoutine:
    return false
  else:
    discard
  for child in expr.children:
    if not api.spellableDefault(child): return false
  true

proc fieldDefault(typ: NativeType, field: NativeField, api: NativeApi,
    names: Table[string, string], context: var DefaultRenderContext): string =
  ## The producer default of a mirrored field, spelled for the stand-in.
  for (name, value) in typ.standInDefaults:
    if name != field.name: continue
    if value.len > 0:
      for (exprName, expression) in typ.standInDefaultExprs:
        if exprName == name and api.spellableDefault(expression):
          result = renderDefault(expression, names, context)
          if result.len > 0: return
    fail("stand-in " & typ.name & " cannot reproduce the default of field " &
      field.name & "; its value must use literals, sets, enum members or " &
      "conversions of types the bindings can spell, or be set in a producer constructor")

proc placeAlignment(members: var seq[Member], baseSize, payloadSize, alignment: int) =
  ## Starts a member at the first payload offset with the producer's alignment.
  ## Private storage may hide that boundary inside one padding span. When the
  ## own fields have no such boundary, the base supplies the alignment.
  if alignment <= 1: return
  var boundary = ((baseSize + alignment - 1) div alignment) * alignment
  while boundary < payloadSize:
    for index, member in members:
      if member.offset == boundary:
        members[index].aligned = true
        return
      if member.padding and member.offset < boundary and
          boundary < member.offset + member.size:
        let tail = Member(offset: boundary, size: member.offset + member.size - boundary,
          padding: true, aligned: true)
        members[index].size = boundary - member.offset
        members.insert(tail, index + 1)
        return
    boundary += alignment

proc layoutMembers(typ: NativeType, probe: LayoutProbe, api: NativeApi,
    names: Table[string, string], payloadSize, payloadAlignment, baseSize: int,
    defaults: var DefaultRenderContext): seq[Member] =
  var mirrored: seq[Member]
  for fieldName in typ.standInFields:
    var field: NativeField
    var found = false
    for part in typ.record:
      if part.kind == nrField and part.field.name == fieldName:
        field = part.field
        found = true
        break
    var visiting: HashSet[string]
    if not found or not api.expressible(field.typeSymbol, visiting):
      continue
    let expression = knownTypeExpression(field.typeSymbol, names)
    if expression.len == 0:
      continue
    mirrored.add Member(
      name: fieldName,
      typeExpression: expression,
      default: typ.fieldDefault(field, api, names, defaults),
      offset: probe.call(typ.sharedHookPrefix & "FieldOffset_" & fieldName),
      size: probe.call(typ.sharedHookPrefix & "FieldSize_" & fieldName),
    )
  # A padded field's initializer would never run for consumer-built objects.
  for (name, _) in typ.standInDefaults:
    if not mirrored.anyIt(it.name == name):
      fail("stand-in " & typ.name & " cannot initialize field " & name &
        ", which has a default but is private, declared in a `when` or `case` " &
        "section, or of a type the bindings cannot spell; remove the default and " &
        "set it in a producer constructor")
  mirrored.sort(proc(a, b: Member): int = cmp(a.offset, b.offset))
  var cursor = baseSize
  for member in mirrored:
    if member.offset < cursor:
      fail("stand-in " & typ.name & " field " & member.name &
        " overlaps preceding storage at offset " & $member.offset)
    if member.offset > cursor:
      result.add Member(offset: cursor, size: member.offset - cursor, padding: true)
    result.add member
    cursor = member.offset + member.size
  if payloadSize > cursor:
    result.add Member(offset: cursor, size: payloadSize - cursor, padding: true)
  result.placeAlignment(baseSize, payloadSize, payloadAlignment)

proc standInDeclaration(typ: NativeType, api: NativeApi, names: Table[string, string],
    probe: LayoutProbe, checks, loadChecks: var seq[string],
    defaults: var DefaultRenderContext): string =
  let prefix = typ.sharedHookPrefix
  let payloadSize = probe.call(prefix & "PayloadSize")
  let payloadAlignment = probe.call(prefix & "PayloadAlignment")
  let baseSize = probe.call(prefix & "BasePayloadSize")
  let baseIndex = api.findType(typ.baseTypeSymbol)
  let base =
    if baseIndex >= 0 and api.types[baseIndex].imported:
      knownTypeExpression(api.types[baseIndex].nifSymbol, names)
    elif typ.baseSemanticSymbol.startsWith("RootObj."):
      "RootObj"
    else:
      fail("stand-in " & typ.name & " inherits from " &
        typ.baseSemanticSymbol.symbolName & ", which must be RootObj, a stand-in, " &
        "or a subclassable type import")
  let typeName = nimIdentifier(typ.name)
  result.add "    " & typeName & "* = ref object of " & base & "\n"
  var paddingIndex = 0
  let members = typ.layoutMembers(probe, api, names, payloadSize, payloadAlignment,
    baseSize, defaults)
  for member in members:
    let pragma = if member.aligned: " {.align(" & $payloadAlignment & ").}" else: ""
    if member.padding:
      result.add "      binny" & typ.name & "Private" & $paddingIndex & pragma &
        ": array[" & $member.size & ", byte]\n"
      inc paddingIndex
    else:
      result.add "      " & nimIdentifier(member.name) & "*" & pragma & ": " &
        member.typeExpression &
        (if member.default.len > 0: " = " & member.default else: "") & "\n"
  let payload = "typeof(default(" & typeName & ")[])"
  checks.add "  doAssert sizeof(" & payload & ") == " & $payloadSize
  checks.add "  doAssert alignof(" & payload & ") == " & $payloadAlignment
  for member in members:
    if not member.padding:
      checks.add "  doAssert offsetOf(" & payload & ", " & nimIdentifier(member.name) &
        ") == " & $member.offset

  # A rebuilt library can move fields without changing the payload size.
  # Compare the loaded library with this declaration before any objects cross.
  template probe(name, suffix: string): string =
    loadChecks.add "proc binny" & typeName & name & "(): int {.importc: " &
      (prefix & suffix).escape & ", dynlib: nativeLibrary.}"
    "binny" & typeName & name & "()"
  var conditions = @[
    probe("PayloadSize", "PayloadSize") & " == sizeof(" & payload & ")",
    probe("PayloadAlignment", "PayloadAlignment") & " == alignof(" & payload & ")",
    probe("BasePayloadSize", "BasePayloadSize") & " == " & $baseSize,
  ]
  for member in members:
    if not member.padding:
      let field = nimIdentifier(member.name)
      conditions.add probe("Offset_" & member.name, "FieldOffset_" & member.name) &
        " == offsetOf(" & payload & ", " & field & ")"
      conditions.add probe("Size_" & member.name, "FieldSize_" & member.name) &
        " == sizeof(default(" & payload & ")." & field & ")"
  loadChecks.add "doAssert " & conditions.join(" and\n    ") & ",\n  " &
    ("stand-in " & typ.name & " no longer matches the loaded library; " &
      "regenerate the bindings and rebuild the consumer").escape

proc enumDeclaration(typ: NativeType): string =
  result.add "    " & nimIdentifier(typ.name) & "*"
  if typ.size in [1'i64, 2, 4, 8]:
    result.add " {.size: " & $typ.size & ".}"
  result.add " = enum\n"
  for value in typ.enumValues:
    result.add "      " & nimIdentifier(value.name) & " = " & value.enumValueExpression & "\n"

proc sharedElementName(api: NativeApi, symbol: string): string =
  ## Spells a named container's element inside the shared enum module: a
  ## builtin, or an enum that moves there too. Returns "" otherwise.
  let builtin = builtinTypeId(symbol)
  if builtin.len > 0: return builtin
  let simple = simpleBuiltinType(symbol)
  if simple.len > 0: return simple
  let index = api.findType(symbol)
  if index >= 0 and api.types[index].kind == ntEnum and not api.types[index].imported and
      not api.types[index].privateContractType:
    return nimIdentifier(api.types[index].name)

proc containerDeclaration(api: NativeApi, typ: NativeType): string =
  let element = api.sharedElementName(typ.elementTypeSymbol)
  let container = if typ.kind == ntSet: "set" else: "seq"
  "    " & nimIdentifier(typ.name) & "* = " & container & "[" & element & "]\n"

proc collectFieldEnums(api: NativeApi, symbol: string, found: var seq[int],
    visiting: var HashSet[string]) =
  ## Finds reconstructed enums a stand-in field uses, directly or as elements,
  ## and named sets and sequences of them such as `Traits = set[Trait]`.
  if symbol.len == 0 or symbol in visiting or builtinTypeId(symbol).len > 0: return
  visiting.incl symbol
  let index = api.findType(symbol)
  if index < 0: return
  let typ = api.types[index]
  if (typ.imported and typ.kind != ntImportedGeneric) or builtinTypeId(typ.typeId).len > 0: return
  if typ.kind == ntEnum:
    if not typ.privateContractType and index notin found: found.add index
    return
  if typ.kind in {ntSequence, ntSet, ntArray, ntPointer, ntRef, ntUncheckedArray,
      ntRange, ntImportedGeneric}:
    api.collectFieldEnums(typ.elementTypeSymbol, found, visiting)
    api.collectFieldEnums(typ.indexTypeSymbol, found, visiting)
    for argument in typ.genericArguments:
      api.collectFieldEnums(argument, found, visiting)
  # The runtime declares a named container, which the stand-ins cannot import.
  if typ.kind in {ntSet, ntSequence} and typ.nifSymbol != typ.typeId and
      not typ.privateContractType and index notin found and
      api.sharedElementName(typ.elementTypeSymbol).len > 0:
    found.add index

proc generateStandIns*(
    api: var NativeApi, outputPath, libraryPath: string,
    libraryNameStrdefine = false,
): seq[StandInFile] =
  ## Places stand-in modules beside ``outputPath`` and points the API's imports
  ## at them. Reads layouts from the built library at ``libraryPath``.
  var groups: OrderedTable[string, seq[int]]
  for index, typ in api.types:
    if typ.standIn:
      if typ.declaringSource.len == 0:
        fail("stand-in " & typ.name & " has no declaring source")
      groups.mgetOrPut(typ.declaringSource, @[]).add index
  if groups.len == 0:
    return
  # Other imports from a replaced module would compile the producer source again.
  for index, typ in api.types:
    if typ.imported and not typ.standIn and typ.declaringSource in groups:
      if typ.kind != ntEnum:
        fail("type import " & typ.name & " comes from " & typ.declaringSource &
          ", which a stand-in replaces; select it as a stand-in or opaque type, " &
          "or move it to another module")
      groups[typ.declaringSource].add index

  let root = standInRoot(outputPath)
  var modulePaths: Table[string, string]
  var groupIndex = 0
  for source, members in groups:
    let moduleName = source.splitFile.name
    let path = root / $groupIndex / (moduleName & ".nim")
    # The package name is part of each type's runtime identity. A marker
    # beside the stand-in names the producer package wherever the bindings live.
    # A producer outside every package belongs to `unknown`, which the
    # compiler also derives from a file named `unknown.nimble`.
    result.add (path.parentDir / (nimblePackageName(source) & ".nimble"),
      "# Generated by nim_native_dynlib; do not edit.\n" &
      "# Names the Nim package of this stand-in, which is part of its type identity.\n")
    for index in members:
      let typ = api.types[index]
      if typ.standIn and typ.nifSymbol.symbolDisambiguator notin ["", "0"]:
        fail("stand-in " & typ.name & " follows another symbol with the same name in " &
          source & "; rename one of them")
    let importPath = (path.changeFileExt("")).replace('\\', '/').escape
    modulePaths[source] = path
    for index in members:
      api.types[index].importModule = importPath
    inc groupIndex
  # Enums carry no runtime identity. Declare those used by stand-in fields in a
  # shared module that both the stand-ins and the runtime import, rather than
  # in the runtime, which the stand-ins cannot import.
  var fieldEnums: seq[int]
  for typ in api.types:
    if typ.standIn:
      for part in typ.record:
        if part.kind == nrField and part.field.name in typ.standInFields:
          var visiting: HashSet[string]
          api.collectFieldEnums(part.field.typeSymbol, fieldEnums, visiting)
  if fieldEnums.len > 0:
    let path = root / "binnyStandInEnums.nim"
    let importPath = path.changeFileExt("").replace('\\', '/').escape
    var content = "# Generated by nim_native_dynlib; do not edit.\n" &
      "## Enums and named sets of them, shared by the stand-ins and the runtime.\n\n" &
      "type\n"
    # Render before marking the types imported: a named set spells its enum.
    for index in fieldEnums:
      let typ = api.types[index]
      content.add(
        if typ.kind == ntEnum: typ.enumDeclaration else: api.containerDeclaration(typ)
      )
      content.add "\n"
    for index in fieldEnums:
      api.types[index].imported = true
      api.types[index].exported = true
      api.types[index].importModule = importPath
    result.add (path, content)
  for typ in api.types:
    if typ.importModule.startsWith(standInModulePrefix):
      fail("type " & typ.name & " would import " &
        typ.importModule[standInModulePrefix.len .. ^1] &
        ", which a stand-in replaces; select it in typeImports or opaqueTypes")

  var probe: LayoutProbe
  probe.open(libraryPath)
  defer: probe.close()
  let aliases = importAliases(api)
  let qualified = typeNames(api, qualifyImports = true)
  for source, members in groups:
    let path = modulePaths[source]
    let ownModule = api.types[members[0]].importModule
    let ownAlias = aliases[ownModule]
    var names: Table[string, string]
    for symbol, expression in qualified:
      names[symbol] = expression.withoutQualifier(ownAlias)
    var modules: HashSet[string]
    var declarations, checks, loadChecks, hooks: seq[string]
    var enumCount = 0
    var defaults: DefaultRenderContext
    defaults.reservedNames = api.moduleNames
    for index in members:
      let typ = api.types[index]
      if typ.kind == ntEnum:
        # Enums come first: field defaults can name their members.
        declarations.insert(typ.enumDeclaration, enumCount)
        inc enumCount
        continue
      var visiting: HashSet[string]
      api.referencedModules(typ.baseTypeSymbol, modules, visiting)
      for part in typ.record:
        if part.kind == nrField and part.field.name in typ.standInFields:
          var expressibleVisit: HashSet[string]
          if api.expressible(part.field.typeSymbol, expressibleVisit):
            api.referencedModules(part.field.typeSymbol, modules, visiting)
      declarations.add typ.standInDeclaration(api, names, probe, checks, loadChecks,
        defaults)
      let prefix = typ.sharedHookPrefix
      hooks.add "proc " & prefix & "DestroyPayload(value: pointer) {.importc, dynlib: nativeLibrary.}\n" &
        "proc `=destroy`(value: typeof(default(" & nimIdentifier(typ.name) & ")[])) =\n" &
        "  " & prefix & "DestroyPayload(addr value)\n"
    modules.excl ownModule
    var content = "# Generated by nim_native_dynlib; do not edit.\n"
    content.add "# Generated modules import every module their declarations might name.\n{.warning[UnusedImport]: off.}\n"
    content.add "## Stand-in for " & source.extractFilename &
      ". Consumers compile it instead of the producer module.\n\n"
    content.add "import std/macros\n"
    content.add api.systemImport
    for module in sorted(toSeq(modules)):
      let name = nimIdentifier(module.importModuleName)
      content.add "import " & module &
        (if aliases[module] != name: " as " & aliases[module] else: "") & "\n"
    for index, module in defaults.imports:
      content.add "from " & module & " as " &
        defaults.reservedNames.moduleAlias("binnyDefaultImport" & $index) & " import nil\n"
    content.add "\nconst nativeLibrary"
    if libraryNameStrdefine:
      content.add " {.strdefine.}"
    content.add " = " & libraryPath.escape & "\n\n"
    content.add relocationMacro()
    content.add "binnyDeclaredIn(" & source.escape & "):\n  type\n"
    content.add declarations.join("\n")
    content.add "\n"
    content.add hooks.join("\n")
    if checks.len > 0:
      content.add "\nstatic:\n" & checks.join("\n") & "\n"
    if loadChecks.len > 0:
      content.add "\n" & loadChecks.join("\n") & "\n"
    result.add (path, content)
