import std/[sequtils, sets, strutils, tables]
import model

type
  NativeArtifactError* = object of ValueError

  MangledType = object
    name: string
    arguments: seq[MangledType]

  MangledCursor = object
    value: string
    position: int

  DefaultRenderContext* = object
    imports*: seq[string]
    reservedNames*: HashSet[string]
    routines: seq[string]
    eligibleRoutines: Table[string, NativeProc]

  RoutineSignature = tuple[name, types: string]

template withTypeContext(context: string, body: untyped) =
  try:
    body
  except NativeArtifactError as error:
    error.msg.add "\nRequired by " & context & "."
    raise

func routineContext(proc_info: NativeProc): string =
  "routine " & proc_info.name & " (" &
    (if proc_info.declaringSource.len > 0: proc_info.declaringSource else: proc_info.nifSymbol) & ")"

func typeContext(typ: NativeType): string =
  "type " & typ.name & " (" &
    (if typ.declaringSource.len > 0: typ.declaringSource else: typ.nifSymbol) & ")"

proc recordTypeUses(record: seq[NativeRecordPart]): seq[tuple[symbol, context: string]] =
  for part in record:
    case part.kind
    of nrField:
      result.add (part.field.typeSymbol, "field " & part.field.name)
    of nrCase:
      result.add (part.discriminant.typeSymbol, "field " & part.discriminant.name)
      for branch in part.branches:
        result.add recordTypeUses(branch.record)

proc typeContext(typ: NativeType, api: NativeApi): string =
  # Trace references backwards only on failure, so an internal dependency
  # also reports the public signature that made it necessary.
  result = typeContext(typ)
  var pending = @[(typ: typ, path: result)]
  var visited: HashSet[string]
  var position = 0
  while position < pending.len:
    let current = pending[position]
    inc position
    if current.typ.nifSymbol in visited:
      continue
    visited.incl current.typ.nifSymbol
    let symbols = (@[current.typ.nifSymbol, current.typ.typeId] &
      current.typ.equivalentTypeSymbols).filterIt(it.len > 0)
    for routine in api.procs:
      if routine.returnTypeSymbol in symbols:
        return current.path & " <- return type of " & routineContext(routine)
      for param in routine.params:
        if param.typeSymbol in symbols:
          return current.path & " <- parameter " & param.name & " of " & routineContext(routine)
    for owner in api.types:
      var uses = recordTypeUses(owner.record)
      uses.add (owner.elementTypeSymbol, "element")
      uses.add (owner.baseTypeSymbol, "base")
      uses.add (owner.indexTypeSymbol, "index")
      uses.add (owner.procInfo.returnTypeSymbol, "return type")
      for argument in owner.genericArguments:
        uses.add (argument, "generic argument")
      for param in owner.procInfo.params:
        uses.add (param.typeSymbol, "parameter " & param.name)
      for use in uses:
        if use.symbol.len > 0 and use.symbol in symbols:
          pending.add (owner, current.path & " <- " & use.context & " of " & typeContext(owner))
          break

func isNimKeyword(value: string): bool =
  let normalized = value.replace("_", "").toLowerAscii
  case normalized
  of "addr", "and", "as", "asm", "atomic", "bind", "block", "break", "case", "cast",
      "concept", "const", "continue", "converter", "defer", "discard", "distinct",
      "div", "do", "elif", "else", "end", "enum", "except", "export", "finally", "for",
      "from", "func", "generic", "if", "import", "in", "include", "interface", "is",
      "isnot", "iterator", "let", "lent", "macro", "method", "mixin", "mod", "nil",
      "not", "notin", "object", "of", "or", "out", "proc", "ptr", "raise", "ref",
      "return", "shl", "shr", "static", "template", "try", "tuple", "type", "using",
      "var", "when", "while", "with", "without", "xor", "yield":
    true
  else:
    false

func isNimIdentifier(value: string): bool =
  if value.len == 0 or value[0] notin {'a' .. 'z', 'A' .. 'Z', '_'}:
    return false
  for ch in value:
    if ch notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}:
      return false
  not isNimKeyword(value)

func nimIdentifier*(value: string): string =
  if value.isNimIdentifier:
    value
  else:
    "`" & value.replace("`", "") & "`"

func enumValueExpression*(typeName, value: string): string =
  ## Qualifies an enum member; `bool`'s members are the plain literals.
  if typeName == "bool" or typeName.endsWith(".bool"):
    value
  else:
    typeName & "." & nimIdentifier(value)

func builtinTypeId*(symbol: string): string =
  if not symbol.startsWith("`t"):
    return
  let dot = symbol.find('.')
  if dot < 3:
    return
  case parseInt(symbol[2 ..< dot])
  of 1: "bool"
  of 2: "char"
  of 5: "typeof(nil)"
  of 26: "pointer"
  of 28: "string"
  of 29: "cstring"
  of 31: "int"
  of 32: "int8"
  of 33: "int16"
  of 34: "int32"
  of 35: "int64"
  of 36: "float"
  of 37: "float32"
  of 38: "float64"
  of 40: "uint"
  of 41: "uint8"
  of 42: "uint16"
  of 43: "uint32"
  of 44: "uint64"
  else: ""

func isBuiltinType(typ: NativeType): bool =
  (typ.kind != ntAlias and builtinTypeId(typ.typeId).len > 0) or
    (typ.kind == ntRange and typ.name in ["Natural", "Positive"])

func simpleBuiltinType*(symbol: string): string =
  case symbol
  of "bool", "char", "string", "cstring", "pointer", "int", "int8", "int16", "int32",
      "int64", "uint", "uint8", "uint16", "uint32", "uint64", "float", "float32",
      "float64", "cchar", "cschar", "cshort", "cint", "clong", "clonglong", "cuchar",
      "cushort", "cuint", "culong", "culonglong", "cfloat", "cdouble", "csize_t":
    result = symbol

func isAnonymousGenericType(typ: NativeType): bool =
  typ.nifSymbol.len > 0 and typ.nifSymbol == typ.typeId and
    typ.kind in {ntArray, ntSequence, ntSet, ntPointer, ntRef, ntUncheckedArray, ntRange}

proc rangeExpression(typ: NativeType, base: string): string =
  if typ.rangeLow.len == 0 or typ.rangeHigh.len == 0:
    raise newException(NativeArtifactError, "native ABI range has no resolved bounds: " & typ.name)
  "range[" & base & "(" & typ.rangeLow & ").." & base & "(" & typ.rangeHigh & ")]"

func knownTypeExpression*(symbol: string, names: Table[string, string]): string =
  if symbol.len == 0:
    return
  if symbol in names:
    return names[symbol]
  result = builtinTypeId(symbol)
  if result.len == 0:
    result = simpleBuiltinType(symbol)

proc knownProcTypeExpression(
    procInfo: NativeProc, names: Table[string, string]
): string =
  var parts: seq[string]
  for index, param in procInfo.params:
    let typeExpression = knownTypeExpression(param.typeSymbol, names)
    if typeExpression.len == 0:
      return
    let paramName =
      if param.name.len > 0: nimIdentifier(param.name) else: "arg" & $index
    let modifier = if param.byVar: "var " elif param.bySink: "sink " else: ""
    parts.add paramName & ": " & modifier & typeExpression
  result = (if procInfo.iteratorRoutine: "iterator(" else: "proc(") & parts.join("; ") & ")"
  if procInfo.returnTypeSymbol.len > 0:
    let returnType = knownTypeExpression(procInfo.returnTypeSymbol, names)
    if returnType.len == 0:
      return ""
    let modifier = if procInfo.returnByVar: "var "
                   elif procInfo.returnByLent: "lent " else: ""
    result.add ": " & modifier & returnType
  if procInfo.callConv.len > 0:
    result.add " {." & procInfo.callConv & ".}"
  if procInfo.iteratorRoutine:
    # Keep iterator-type pragmas separate from an enclosing factory routine.
    result = "(" & result & ")"

proc typeSize(api: NativeApi, symbol: string): int64 =
  for candidate in api.types:
    if (candidate.nifSymbol == symbol or candidate.typeId == symbol) and
        candidate.size > 0:
      return candidate.size
  case builtinTypeId(symbol)
  of "bool", "char", "int8", "uint8":
    result = 1
  of "int16", "uint16":
    result = 2
  of "int32", "uint32", "float32":
    result = 4
  of "int", "uint", "int64", "uint64", "float", "float64", "pointer":
    result = 8

proc arrayLength(api: NativeApi, typ: NativeType): int64 =
  if typ.arrayLength >= 0:
    return typ.arrayLength
  if typ.indexTypeSymbol.len > 0:
    for candidate in api.types:
      if (
        candidate.nifSymbol == typ.indexTypeSymbol or
        candidate.typeId == typ.indexTypeSymbol
      ) and candidate.kind == ntEnum:
        return candidate.enumValues.len.int64
  let elementSize = api.typeSize(typ.elementTypeSymbol)
  if elementSize <= 0 or typ.size < 0 or typ.size mod elementSize != 0:
    return -1
  typ.size div elementSize

proc arrayIndexExpression(
    api: NativeApi, typ: NativeType, names: Table[string, string]
): string =
  if typ.indexTypeSymbol.len > 0:
    for indexType in api.types:
      if indexType.typeId == typ.indexTypeSymbol or
          indexType.nifSymbol == typ.indexTypeSymbol:
        let base = knownTypeExpression(indexType.elementTypeSymbol, names)
        let length = api.arrayLength(typ)
        if indexType.kind == ntRange and indexType.isAnonymousGenericType and
            base == "int" and indexType.rangeLow == "0" and length >= 0 and
            indexType.rangeHigh == $(length - 1):
          return $length
        # Defer unresolved indices rather than discarding their lower bound.
        return knownTypeExpression(typ.indexTypeSymbol, names)
    let index = knownTypeExpression(typ.indexTypeSymbol, names)
    if index.len > 0:
      return index
  let length = api.arrayLength(typ)
  if length >= 0:
    result = $length

proc nimType(symbol: string, names: Table[string, string]): string

func enumValueExpression*(value: NativeEnumValue): string =
  ## The ordinal, with the member's custom `$` string when it has one.
  if value.display.len > 0: "(" & $value.ordinal & ", " & value.display.escape & ")"
  else: $value.ordinal

func importModuleName*(module: string): string =
  ## The module name of an import path, including a quoted absolute path.
  module.strip(chars = {'"'}).rsplit('/', 1)[^1]

proc declarationNames(api: NativeApi): HashSet[string] =
  ## Reserve enum members and formals too: both can shadow module qualifiers.
  ## normalize is deliberately conservative about Nim's first-letter casing.
  proc addRecord(record: seq[NativeRecordPart], names: var HashSet[string]) =
    for part in record:
      case part.kind
      of nrField:
        names.incl part.field.name.normalize
      of nrCase:
        names.incl part.discriminant.name.normalize
        for branch in part.branches:
          addRecord(branch.record, names)
  for typ in api.types:
    result.incl typ.name.normalize
    result.incl (typ.name & "_" & typ.nifSymbol.rsplit('.', 1)[^1]).normalize
    for member in typ.enumValues:
      result.incl member.name.normalize
    for param in typ.procInfo.params:
      result.incl param.name.normalize
    addRecord(typ.record, result)
  for routine in api.procs:
    result.incl routine.name.normalize
    for param in routine.params:
      result.incl param.name.normalize
  for hook in api.hooks:
    for param in hook.procInfo.params:
      result.incl param.name.normalize

proc moduleAlias*(reserved: HashSet[string], preferred: string): string =
  ## Keep producer names unchanged; only move the generator's qualifier.
  result = preferred
  while result.normalize in reserved:
    result.add "Binny"
  result = nimIdentifier(result)

proc moduleNames*(api: NativeApi): HashSet[string] =
  ## Also reserve natural import names so fallback aliases cannot capture them.
  result = api.declarationNames
  for typ in api.types:
    if typ.importModule.len > 0:
      result.incl typ.importModule.importModuleName.normalize

proc moduleAlias*(api: NativeApi, preferred: string): string =
  api.moduleNames.moduleAlias(preferred)

proc systemImport*(api: NativeApi): string =
  let alias = api.moduleAlias("system")
  if alias != "system":
    result = "from system as " & alias & " import nil\n"

proc importAliases*(api: NativeApi): Table[string, string] =
  let declared = api.declarationNames
  let system_alias = api.moduleAlias("system")
  let runtime_alias = api.moduleAlias("binnyRuntime")
  var modules: seq[string]
  var counts: Table[string, int]
  var reserved = declared
  reserved.incl system_alias.normalize
  reserved.incl runtime_alias.normalize
  # Reserve natural module names before allocating fallback aliases.
  for typ in api.types:
    if typ.importModule.len > 0 and typ.importModule notin modules:
      modules.add typ.importModule
      counts.mgetOrPut(typ.importModule.importModuleName.normalize, 0).inc
  for module in modules:
    reserved.incl module.importModuleName.normalize
  for index, module in modules:
    let name = module.importModuleName
    if counts[name.normalize] == 1 and name.normalize notin declared and
        name notin [system_alias, runtime_alias]:
      result[module] = nimIdentifier(name)
    else:
      result[module] = reserved.moduleAlias("binnyImport" & $index)
    reserved.incl result[module].normalize

proc typeNames*(api: NativeApi, qualifyImports = false): Table[string, string] =
  let aliases = importAliases(api)
  let system_alias = api.moduleAlias("system")
  var counts: Table[string, int]
  for typ in api.types:
    if not typ.isBuiltinType: counts.mgetOrPut(typ.name, 0).inc
  for typ in api.types:
    if typ.isAnonymousGenericType:
      continue
    elif typ.kind in {ntProc, ntImportedGeneric, ntOpenArray, ntVarargs}:
      continue
    elif typ.kind == ntRange and typ.name in ["Natural", "Positive"]:
      result[typ.nifSymbol] = typ.name
      result[typ.typeId] = typ.name
    elif not typ.isBuiltinType:
      let name =
        if typ.imported and (qualifyImports or counts[typ.name] > 1):
          let moduleName = if typ.importModule.len > 0: aliases[typ.importModule]
            else: system_alias
          moduleName & "." & nimIdentifier(typ.name)
        elif counts[typ.name] <= 1:
          nimIdentifier(typ.name)
        else:
          nimIdentifier(typ.name & "_" & typ.nifSymbol.rsplit('.', 1)[^1])
      result[typ.nifSymbol] = name
      result[typ.typeId] = name
      for symbol in typ.equivalentTypeSymbols:
        result[symbol] = name
  # Explicit imports supply the canonical identity, including dependency aliases.
  for typ in api.types:
    if typ.imported:
      for symbol in typ.equivalentTypeSymbols:
        result[symbol] = result[typ.nifSymbol]

  var changed = true
  while changed:
    changed = false
    for typ in api.types:
      if typ.typeId in result or not (
        typ.isAnonymousGenericType or
        typ.kind in {ntImportedGeneric, ntOpenArray, ntVarargs, ntProc}
      ):
        continue
      var rendered: string
      case typ.kind
      of ntImportedGeneric:
        var arguments: seq[string]
        for argument in typ.genericArguments:
          let expression = knownTypeExpression(argument, result)
          if expression.len == 0:
            break
          arguments.add expression
        if arguments.len == typ.genericArguments.len:
          let head = if typ.importModule.len > 0 and (typ.imported or qualifyImports):
                       aliases[typ.importModule] & "." & nimIdentifier(typ.name)
                     else: nimIdentifier(typ.name)
          rendered = head & "[" & arguments.join(", ") & "]"
      of ntProc:
        rendered = knownProcTypeExpression(typ.procInfo, result)
      of ntSequence, ntSet, ntArray, ntOpenArray, ntVarargs, ntPointer, ntRef, ntUncheckedArray, ntRange:
        let element = knownTypeExpression(typ.elementTypeSymbol, result)
        if element.len == 0:
          continue
        case typ.kind
        of ntSequence:
          rendered = "seq[" & element & "]"
        of ntSet:
          rendered = "set[" & element & "]"
        of ntOpenArray:
          rendered = "openArray[" & element & "]"
        of ntVarargs:
          rendered = "varargs[" & element
          if typ.varargsConverter.len > 0:
            rendered.add ", " & nimIdentifier(typ.varargsConverter)
          rendered.add "]"
        of ntPointer:
          rendered = "ptr " & element
        of ntRef:
          rendered = "ref " & element
        of ntUncheckedArray:
          rendered = "UncheckedArray[" & element & "]"
        of ntRange:
          withTypeContext(typeContext(typ, api)):
            rendered = rangeExpression(typ, element)
        of ntArray:
          let index = arrayIndexExpression(api, typ, result)
          if index.len > 0:
            rendered = "array[" & index & ", " & element & "]"
        else:
          discard
      else:
        discard
      if rendered.len > 0:
        result[typ.nifSymbol] = rendered
        result[typ.typeId] = rendered
        changed = true

proc nimType(symbol: string, names: Table[string, string]): string =
  if symbol.len == 0:
    return ""
  if symbol in names:
    return names[symbol]
  let builtin = builtinTypeId(symbol)
  if builtin.len > 0:
    return builtin
  let simpleBuiltin = simpleBuiltinType(symbol)
  if simpleBuiltin.len > 0:
    return simpleBuiltin
  let dot = symbol.find('.')
  let name =
    if dot < 0:
      symbol
    else:
      symbol[0 ..< dot]
  case name
  of "bool", "char", "string", "cstring", "pointer", "int", "int8", "int16", "int32",
      "int64", "uint", "uint8", "uint16", "uint32", "uint64", "float", "float32",
      "float64", "cchar", "cschar", "cshort", "cint", "clong", "clonglong", "cuchar",
      "cushort", "cuint", "culong", "culonglong", "cfloat", "cdouble", "csize_t":
    result = name
  else:
    raise
      newException(NativeArtifactError, "unsupported native ABI type symbol: " & symbol)

proc takeMangledName(cursor: var MangledCursor): string =
  let start = cursor.position
  while cursor.position < cursor.value.len and
      cursor.value[cursor.position] in {'0' .. '9'}:
    inc cursor.position
  if cursor.position == start:
    raise newException(
      NativeArtifactError,
      "native ABI symbol has an invalid length-prefixed name: " & cursor.value,
    )
  let length = parseInt(cursor.value[start ..< cursor.position])
  if length <= 0 or cursor.position + length > cursor.value.len:
    raise newException(
      NativeArtifactError,
      "native ABI symbol has an invalid name length: " & cursor.value,
    )
  result = cursor.value[cursor.position ..< cursor.position + length]
  cursor.position += length

proc parseMangledType(cursor: var MangledCursor): MangledType =
  if cursor.position >= cursor.value.len:
    raise newException(
      NativeArtifactError,
      "native ABI symbol ends before its parameter type: " & cursor.value,
    )
  if cursor.value[cursor.position] == 'N':
    inc cursor.position
    while cursor.position < cursor.value.len and cursor.value[cursor.position] != 'E':
      result.name = takeMangledName(cursor)
    if cursor.position >= cursor.value.len:
      raise newException(
        NativeArtifactError,
        "native ABI symbol has an unterminated nested name: " & cursor.value,
      )
    inc cursor.position
  else:
    result.name = takeMangledName(cursor)

  if cursor.position < cursor.value.len and cursor.value[cursor.position] == 'I':
    inc cursor.position
    while cursor.position < cursor.value.len and cursor.value[cursor.position] != 'E':
      result.arguments.add parseMangledType(cursor)
    if cursor.position >= cursor.value.len:
      raise newException(
        NativeArtifactError,
        "native ABI symbol has unterminated type arguments: " & cursor.value,
      )
    inc cursor.position

proc mangledParameterTypes(symbol: string): seq[MangledType] =
  if not symbol.startsWith("_Z"):
    raise newException(
      NativeArtifactError, "native ABI symbol is not a Nim mangled name: " & symbol
    )
  var cursor = MangledCursor(value: symbol, position: 2)
  discard parseMangledType(cursor)
  while cursor.position < cursor.value.len:
    result.add parseMangledType(cursor)

func normalizedMangledName(name: string): string =
  const objectSuffix = "colonObjectType_"
  result = name
  if result.endsWith(objectSuffix):
    result.setLen(result.len - objectSuffix.len)
  case result
  of "uInt":
    result = "uint"
  of "uInt8":
    result = "uint8"
  of "uInt16":
    result = "uint16"
  of "uInt32":
    result = "uint32"
  of "uInt64":
    result = "uint64"
  else:
    discard

proc renderMangledType(typ: MangledType, names: Table[string, string]): string =
  let name = normalizedMangledName(typ.name)
  case name
  of "openArray", "seq", "varargs":
    if typ.arguments.len != 1:
      raise newException(
        NativeArtifactError,
        name & " expects one type argument in the native ABI symbol",
      )
    result = name & "[" & renderMangledType(typ.arguments[0], names) & "]"
  of "tuple":
    if typ.arguments.len < 2:
      raise newException(
        NativeArtifactError,
        "tuple expects at least two type arguments in the native ABI symbol",
      )
    result = "(" & typ.arguments.mapIt(renderMangledType(it, names)).join(", ") & ")"
  of "ref":
    if typ.arguments.len != 1:
      raise newException(
        NativeArtifactError, "ref expects one type argument in the native ABI symbol"
      )
    result = renderMangledType(typ.arguments[0], names)
  of "ptr", "var", "lent":
    if typ.arguments.len != 1:
      raise newException(
        NativeArtifactError,
        name & " expects one type argument in the native ABI symbol",
      )
    result = name & " " & renderMangledType(typ.arguments[0], names)
  else:
    if typ.arguments.len > 0:
      let publicName =
        case name
        of "GVec2": "Vec2"
        of "GVec3": "Vec3"
        of "GVec4": "Vec4"
        of "GMat2": "Mat2"
        of "GMat3": "Mat3"
        of "GMat4": "Mat4"
        else: ""
      if publicName.len > 0 and typ.arguments.len == 1 and
          normalizedMangledName(typ.arguments[0].name) == "float32":
        for generatedName in names.values:
          if generatedName == publicName:
            return generatedName
      raise newException(
        NativeArtifactError,
        "unsupported generic type in native ABI symbol: " & typ.name,
      )
    case name
    of "bool", "char", "string", "cstring", "pointer", "int", "int8", "int16", "int32",
        "int64", "uint", "uint8", "uint16", "uint32", "uint64", "float", "float32",
        "float64":
      result = name
    else:
      for generatedName in names.values:
        if generatedName == name:
          return generatedName
      raise newException(
        NativeArtifactError, "native ABI symbol references an unknown type: " & typ.name
      )

proc generateField(
    field: NativeField, names: Table[string, string], indent: string
): string =
  withTypeContext("field " & field.name):
    result.add indent & nimIdentifier(field.name)
    if field.exported:
      result.add "*"
    result.add ": " & (
      if field.storageType.len > 0: field.storageType
      else: nimType(field.typeSymbol, names)
    ) & "\n"

proc generateRecord(
    record: seq[NativeRecordPart], names: Table[string, string], indent: string
): string =
  for part in record:
    case part.kind
    of nrField:
      result.add generateField(part.field, names, indent)
    of nrCase:
      result.add indent & "case " & nimIdentifier(part.discriminant.name)
      if part.discriminant.exported:
        result.add "*"
      result.add ": " & nimType(part.discriminant.typeSymbol, names) & "\n"
      for branch in part.branches:
        if branch.isElse:
          result.add indent & "else:\n"
        else:
          result.add indent & "of " & branch.selectors.join(", ") & ":\n"
        if branch.record.len == 0:
          result.add indent & "  discard\n"
        else:
          result.add generateRecord(branch.record, names, indent & "  ")

proc generateTuple(
    record: seq[NativeRecordPart], names: Table[string, string]
): string =
  for part in record:
    if part.kind != nrField:
      raise newException(
        NativeArtifactError, "native ABI tuple cannot contain a case section"
      )
    result.add "    " & nimIdentifier(part.field.name) & ": " &
      nimType(part.field.typeSymbol, names) & "\n"

func isStandaloneTypeDeclaration*(typ: NativeType): bool =
  not typ.isBuiltinType and not typ.imported and
    typ.kind notin {ntImportedGeneric, ntOpenArray, ntVarargs, ntProc} and
    not typ.isAnonymousGenericType

proc generateTypes(api: NativeApi, names: Table[string, string],
    exportPrivateContractTypes: bool): string =
  let system_alias = api.moduleAlias("system")
  let types = api.types.filterIt(it.isStandaloneTypeDeclaration)
  if types.len == 0:
    return
  result.add "type\n"
  # Case discriminants and their selectors need complete enum declarations,
  # even though other fields can refer forward within the same type section.
  for typ in types.filterIt(it.kind == ntEnum) & types.filterIt(it.kind != ntEnum):
    withTypeContext(typeContext(typ, api)):
      let exportMark = if typ.privateContractType and not exportPrivateContractTypes: "" else: "*"
      if typ.opaqueRootRef:
        result.add "  " & names[typ.nifSymbol] & exportMark &
          " = distinct " & system_alias & ".RootRef\n"
        continue
      if typ.opaqueRef:
        result.add "  " & names[typ.nifSymbol] & exportMark & " = distinct pointer\n"
        continue
      result.add "  " & names[typ.nifSymbol] & exportMark
      var pragmas: seq[string] = @[]
      if typ.inheritable:
        pragmas.add "inheritable"
      if typ.packed:
        pragmas.add "packed"
      if typ.union:
        pragmas.add "union"
      if typ.kind == ntEnum and typ.size in [1'i64, 2, 4, 8]:
        pragmas.add "size: " & $typ.size
      if pragmas.len > 0:
        result.add " {." & pragmas.join(", ") & ".}"
      result.add " = "
      case typ.kind
      of ntObject:
        result.add "object"
      of ntRefObject:
        result.add "ref object"
      of ntAlias:
        result.add nimType(typ.elementTypeSymbol, names) & "\n\n"
        continue
      of ntDistinct:
        result.add "distinct " & nimType(typ.elementTypeSymbol, names) & "\n\n"
        continue
      of ntPointer:
        if typ.anonymousObjectPointer:
          result.add "ptr object\n\n"
        else:
          result.add "ptr " & nimType(typ.elementTypeSymbol, names) & "\n\n"
        continue
      of ntRef:
        result.add "ref " & nimType(typ.elementTypeSymbol, names) & "\n\n"
        continue
      of ntUncheckedArray:
        result.add "UncheckedArray[" & nimType(typ.elementTypeSymbol, names) & "]\n\n"
        continue
      of ntArray:
        let index = arrayIndexExpression(api, typ, names)
        if index.len == 0:
          raise newException(
            NativeArtifactError, "unsupported native ABI array layout: " & typ.nifSymbol
          )
        result.add "array[" & index & ", " & nimType(typ.elementTypeSymbol, names) &
          "]\n\n"
        continue
      of ntSequence:
        result.add "seq[" & nimType(typ.elementTypeSymbol, names) & "]\n\n"
        continue
      of ntSet:
        result.add "set[" & nimType(typ.elementTypeSymbol, names) & "]\n\n"
        continue
      of ntTuple:
        result.add "tuple\n"
        result.add generateTuple(typ.record, names)
        result.add "\n"
        continue
      of ntOpenArray, ntVarargs:
        raise newException(
          NativeArtifactError, "open arrays and varargs are not standalone type declarations"
        )
      of ntProc:
        raise newException(
          NativeArtifactError, "proc types are not standalone type declarations"
        )
      of ntRange:
        result.add rangeExpression(typ, nimType(typ.elementTypeSymbol, names)) & "\n\n"
        continue
      of ntImportedGeneric:
        raise newException(
          NativeArtifactError, "imported generic native ABI types are not declarations"
        )
      of ntEnum:
        result.add "enum\n"
        for value in typ.enumValues:
          result.add "    " & nimIdentifier(value.name) & " = " & value.enumValueExpression & "\n"
        result.add "\n"
        continue
      if typ.baseTypeSymbol.len > 0:
        result.add " of " & nimType(typ.baseTypeSymbol, names)
      result.add "\n"
      result.add generateRecord(typ.record, names, "    ")
      result.add "\n"

proc generateOpaqueRefHelpers*(
    api: NativeApi, names: Table[string, string], types: openArray[NativeType],
    library = "nativeLibrary"
): string =
  let system_alias = api.moduleAlias("system")
  var sharedRoots: HashSet[string]
  for typ in api.types:
    if typ.sharedRootRef:
      sharedRoots.incl typ.nifSymbol
  for typ in types:
    if not typ.opaqueRef:
      continue
    let name = names[typ.nifSymbol]
    let prefix = typ.opaqueHookPrefix
    result.add "converter " & prefix & "Nil*(value: typeof(nil)): " & name &
      " {.inline.} = default(" & name & ")\n"
    let exportsIsNil = api.procs.anyIt(
      cmpIgnoreStyle(it.name, "isNil") == 0 and it.params.len == 1 and
      names.getOrDefault(it.params[0].typeSymbol) == name
    )
    if not exportsIsNil:
      let base = if typ.opaqueRootRef: system_alias & ".RootRef" else: "pointer"
      result.add "proc isNil*(value: " & name & "): bool {.inline.} = " & base & "(value).isNil\n"
    let exportsEquality = api.procs.anyIt(
      it.name == "==" and it.params.len == 2 and
      names.getOrDefault(it.params[0].typeSymbol) == name and
      names.getOrDefault(it.params[1].typeSymbol) == name
    )
    if not exportsEquality:
      result.add "proc `==`*(a, b: " & name & "): bool {.borrow.}\n"
    if typ.opaqueAncestors.anyIt(it in sharedRoots):
      result.add "proc " & prefix & "IsInstance(value: " & system_alias & ".RootRef): bool " &
        "{.importc, dynlib: " & library & ".}\n"
    if typ.opaqueAncestors.len > 0:
      # Type-level clients can look up inherited declarations in ancestor order.
      result.add "template binnyOpaqueBaseType*(_: typedesc[" & name &
        "]): typedesc = " & names[typ.opaqueAncestors[0]] & "\n"
    for index, ancestor in typ.opaqueAncestors:
      let base = names[ancestor]
      result.add "converter " & prefix & "Upcast" & $index & "*(value: " & name &
        "): " & base & " {.inline.} = " & base & "(" & system_alias & ".RootRef(value))\n"
      if ancestor in sharedRoots:
        result.add "proc `of`*(value: " & base & "; target: typedesc[" & name &
          "]): bool {.inline.} = " & prefix & "IsInstance(" & system_alias & ".RootRef(value))\n"
        result.add "proc toOpaque*(value: " & base & "; target: typedesc[" & name &
          "]): " & name & " =\n"
        result.add "  if not " & system_alias & ".isNil(value) and not " & prefix &
          "IsInstance(" & system_alias & ".RootRef(value)):\n"
        result.add "    raise newException(ObjectConversionDefect, \"invalid opaque reference conversion\")\n"
        result.add "  " & name & "(" & system_alias & ".RootRef(value))\n"
    result.add "\n"

proc generateFieldChecks(
    typeName: string,
    record: seq[NativeRecordPart],
    indent: string,
    exportedOnly = false,
): string =
  for part in record:
    case part.kind
    of nrField:
      if part.field.offset >= 0 and (not exportedOnly or part.field.exported):
        result.add indent & "doAssert offsetOf(" & typeName & ", " &
          nimIdentifier(part.field.name) & ") == " & $part.field.offset & "\n"
    of nrCase:
      if part.discriminant.offset >= 0 and
          (not exportedOnly or part.discriminant.exported):
        result.add indent & "doAssert offsetOf(" & typeName & ", " &
          nimIdentifier(part.discriminant.name) & ") == " & $part.discriminant.offset &
          "\n"
      for branch in part.branches:
        result.add generateFieldChecks(typeName, branch.record, indent, exportedOnly)

proc generateStaticChecks(api: NativeApi, names: Table[string, string]): string =
  let types = api.types.filterIt(
    not it.isBuiltinType and it.kind notin {ntOpenArray, ntVarargs, ntProc}
  )
  result.add """
static:
  when not defined(useMalloc):
    {.error: "Binny native dynlib wrappers require -d:useMalloc.".}
  when not (defined(gcArc) or defined(gcAtomicArc) or defined(gcOrc)):
    {.error: "Binny native dynlib wrappers require --mm:arc, --mm:atomicArc, or --mm:orc.".}
"""
  if api.types.anyIt(it.sharedRootRef):
    result.add "  when not defined(c) or querySetting(SingleValueSetting.command) in [\"m\", \"sem\"]:\n"
    result.add "    {.error: \"Shared subclassable native references require nim c with the normal C backend.\".}\n"
  let raising = api.procs.filterIt(it.mayRaise)
  if raising.len > 0:
    let procNames = raising.mapIt(it.name).join(", ")
    result.add "  when defined(features.binny.forbidExceptions):\n"
    result.add "    {.error: " & (
      "This Binny binding contains raising exports (" & procNames &
        "); remove -d:features.binny.forbidExceptions or do not import this binding."
    ).escape & ".}\n"
    result.add "  when not compileOption(\"exceptions\", \"goto\"):\n"
    result.add "    {.error: " & (
      "This Binny binding contains raising exports (" & procNames &
        "); recompile with --exceptions:goto."
    ).escape & ".}\n"
    result.add "  when defined(gcOrc) or not (defined(gcArc) or defined(gcAtomicArc)):\n"
    result.add "    {.error: \"Binny exception bridging requires ARC or atomic ARC; ORC is not supported.\".}\n"
  for typ in types:
    # Internal anonymous descriptors can have layout evidence without a
    # corresponding client declaration. A public use still requires a name.
    if typ.isAnonymousGenericType and typ.typeId notin names:
      continue
    withTypeContext(typeContext(typ, api)):
      let typeName =
        if typ.isAnonymousGenericType:
          nimType(typ.typeId, names)
        elif typ.kind == ntImportedGeneric:
          nimType(typ.typeId, names)
        else:
          names[typ.nifSymbol]
      if typ.size >= 0:
        result.add "  doAssert sizeof(" & typeName & ") == " & $typ.size & "\n"
      if typ.alignment >= 0:
        result.add "  doAssert alignof(" & typeName & ") == " & $typ.alignment & "\n"
      if typ.kind == ntObject:
        result.add generateFieldChecks(typeName, typ.record, "  ", typ.imported)
      if typ.opaque and not typ.opaqueRootRef:
        result.add "  doAssert sizeof(" & typeName & ") == " & $typ.opaqueSize & "\n"
        result.add "  doAssert alignof(" & typeName & ") == " & $typ.opaqueAlignment & "\n"
        result.add generateFieldChecks(typeName, typ.record, "  ")
  if api.types.anyIt(it.opaque or it.sharedRootRef):
    result.add "  when defined(gcOrc) or not (defined(gcArc) or defined(gcAtomicArc)):\n"
    result.add "    {.error: \"Opaque native types require ARC/atomicARC; ORC tracing is not supported.\".}\n"
  result.add "\n"

func hasLengthArgument(nimType: string): bool =
  nimType.startsWith("openArray[") or nimType.startsWith("varargs[")

proc params(
    procInfo: NativeProc, names: Table[string, string], includeDefaults = false,
    defaults: openArray[string] = [], nilParams: openArray[int] = [], typesOnly = false,
    system_alias = "system",
): string =
  withTypeContext(routineContext(procInfo)):
    var parts: seq[string] = @[]
    let hasHiddenLengths = procInfo.params.anyIt(it.hiddenLengthCount > 0)
    var mangledTypes: seq[MangledType]
    let needsMangledTypes =
      hasHiddenLengths and
      procInfo.params.anyIt(
        it.hiddenLengthCount > 0 and
          (it.typeSymbol notin names or not hasLengthArgument(names[it.typeSymbol]))
      )
    if needsMangledTypes:
      mangledTypes = mangledParameterTypes(procInfo.cSymbol)
      if mangledTypes.len != procInfo.params.len:
        raise newException(
          NativeArtifactError,
          "native ABI symbol parameter count does not match its resolved signature: " &
            procInfo.cSymbol,
        )
    for index, param in procInfo.params:
      var typeName, modifier: string
      if param.hiddenLengthCount > 0:
        if param.hiddenLengthCount != 1:
          raise newException(
            NativeArtifactError,
            "native ABI parameter has an unsupported hidden length count: " & param.name,
          )
        let semanticType =
          if param.typeSymbol in names:
            names[param.typeSymbol]
          else:
            ""
        let logicalType =
          if hasLengthArgument(semanticType):
            semanticType
          else:
            renderMangledType(mangledTypes[index], names)
        if not hasLengthArgument(logicalType):
          raise newException(
            NativeArtifactError,
            "native ABI hidden length is not attached to an open array: " & param.name,
          )
        typeName = logicalType
      else:
        modifier = if param.byVar: "var " elif param.bySink: "sink " else: ""
        typeName = nimType(param.typeSymbol, names)
      let explicitNil = nilParams.len > 0 and index == nilParams[0]
      let declarationType =
        if explicitNil: "typeof(nil)"
        elif index in nilParams: modifier & "(" & typeName & " | typeof(nil))"
        else: modifier & typeName
      if typesOnly:
        parts.add declarationType
        continue
      var declaration = nimIdentifier(param.name) & ": " & declarationType
      if includeDefaults and not explicitNil:
        if param.defaultValue.len > 0:
          declaration.add " = "
          if param.defaultIsEnum:
            declaration.add enumValueExpression(typeName, param.defaultValue)
          else:
            declaration.add param.defaultValue
        elif index < defaults.len and defaults[index].len > 0:
          if defaults[index] == "nil":
            # An opaque reference's nil converter may live in another header.
            declaration.add " = " & system_alias & ".default(" & typeName & ")"
          else:
            declaration.add " = " & defaults[index]
      parts.add declaration
    result = parts.join("; ")

proc arguments(procInfo: NativeProc): string =
  result = procInfo.params.mapIt(nimIdentifier(it.name)).join(", ")

proc iteratorLocalName(proc_info: NativeProc, stem: string): string =
  result = stem
  while proc_info.params.anyIt(cmpIgnoreStyle(it.name, result) == 0):
    result.add "Local"

proc returnDeclaration(proc_info: NativeProc, names: Table[string, string]): string =
  withTypeContext("return type of " & routineContext(proc_info)):
    let return_type = nimType(proc_info.returnTypeSymbol, names)
    if return_type.len > 0:
      result = ": " & (if proc_info.returnByVar: "var "
                       elif proc_info.returnByLent: "lent " else: "") & return_type

proc defaultAlias(items: var seq[string], key, prefix: string): string =
  var index = items.find(key)
  if index < 0:
    index = items.len
    items.add key
  result = prefix & $index

proc explicitNilOverloads(
    api: NativeApi, names: Table[string, string]
): Table[string, seq[seq[int]]] =
  var opaqueRefs, ordinaryRefs: HashSet[string]
  for typ in api.types:
    if typ.opaqueRef:
      opaqueRefs.incl names[typ.nifSymbol]
    elif typ.kind in {ntRef, ntRefObject, ntProc}:
      let name = knownTypeExpression(typ.typeId, names)
      if name.len > 0:
        ordinaryRefs.incl name
  if opaqueRefs.len == 0:
    return

  var original: HashSet[RoutineSignature]
  var candidates: seq[
    tuple[routine: string, key, singleNilKey: RoutineSignature, params: seq[int]]
  ]
  var occurrences: CountTable[RoutineSignature]
  for routine in api.procs:
    if routine.iteratorRoutine:
      continue
    let name = routine.name.normalize
    original.incl (name, params(routine, names, typesOnly = true))
    var nullable: seq[int]
    for index, param in routine.params:
      let typeName = knownTypeExpression(param.typeSymbol, names)
      if not param.byVar and typeName in ordinaryRefs:
        # This existing overload already accepts a literal nil without a converter.
        original.incl (name, params(routine, names, nilParams = [index], typesOnly = true))
      if not param.defaultExpr.isNil and param.defaultExpr.kind == ndLiteral and
          param.defaultExpr.value == "nil" and typeName in opaqueRefs:
        nullable.add index
    for first in 0..<nullable.len:
      let indices = nullable[first..^1]
      let key = (name, params(routine, names, nilParams = indices, typesOnly = true))
      let singleNilKey = (name, params(routine, names, nilParams = [indices[0]], typesOnly = true))
      candidates.add (routine.nifSymbol, key, singleNilKey, indices)
      occurrences.inc key
  for (routine, key, singleNilKey, indices) in candidates:
    if occurrences[key] == 1 and key notin original and singleNilKey notin original:
      result.mgetOrPut(routine, @[]).add indices

proc renderDefault*(
    expr: NativeDefault, names: Table[string, string], context: var DefaultRenderContext
): string =
  if expr.isNil:
    return
  var children: seq[string]
  for child in expr.children:
    let rendered = renderDefault(child, names, context)
    if rendered.len == 0:
      return
    children.add rendered
  case expr.kind
  of ndLiteral:
    result = expr.value
  of ndSystem:
    result = context.reservedNames.moduleAlias("system") & "." & nimIdentifier(expr.value)
  of ndCast, ndEnum:
    let name = knownTypeExpression(expr.typeSymbol, names)
    if name.len > 0:
      result =
        if expr.kind == ndEnum: enumValueExpression(name, expr.value)
        else: name & "(" & children[0] & ")"
  of ndSet:
    result = "{" & children.join(", ") & "}"
  of ndList:
    result = expr.value & "[" & children.join(", ") & "]"
  of ndConstruct:
    let name = knownTypeExpression(expr.typeSymbol, names)
    if name.len > 0:
      result = name & "()"
  of ndImport:
    result = context.reservedNames.moduleAlias(
      context.imports.defaultAlias(expr.importModule, "binnyDefaultImport")) &
      "." & nimIdentifier(expr.value)
  of ndRoutine:
    if expr.value in context.eligibleRoutines:
      result = context.routines.defaultAlias(expr.value, "binnyDefaultProc")
  of ndCall:
    result = children[0] & "(" & children[1..^1].join(", ") & ")"

proc bindingImports*(api: NativeApi): seq[string] =
  var
    imports: seq[string]
  let aliases = importAliases(api)
  for typ in api.types:
    if typ.importModule.len == 0:
      continue
    if typ.importModule notin imports:
      imports.add typ.importModule
      let module_name = nimIdentifier(typ.importModule.importModuleName)
      result.add typ.importModule &
        (if aliases[typ.importModule] != module_name: " as " & aliases[typ.importModule] else: "")

proc generateBindingRuntime*(
    api: NativeApi, libraryOverride = "", libraryNameStrdefine = false,
    includeOpaqueRefHelpers = true,
    exportPrivateContractTypes = false,
): string =
  let
    # A stand-in and another imported module can export the same type name.
    names = typeNames(api, qualifyImports = api.types.anyIt(it.standIn))
    libraryName = if libraryOverride.len > 0: libraryOverride else: api.libraryName
  if libraryName.len == 0:
    raise newException(NativeArtifactError, "native library loader name is empty")
  result.add "# Generated by nim_native_dynlib; do not edit.\n"
  result.add "# Generated modules import every module their declarations might name.\n{.warning[UnusedImport]: off.}\n\n"
  result.add api.systemImport
  let has_shared_refs = api.types.anyIt(it.sharedRootRef)
  if has_shared_refs:
    result.add "import std/compilesettings\n\n"
  let
    reserved_names = api.moduleNames
    assertions_alias = reserved_names.moduleAlias("binnyAbiAssertions")
    check_abi = reserved_names.moduleAlias("binnyCheckAbi")
    has_abi_checks = has_shared_refs or api.types.anyIt(it.opaque)
  if has_abi_checks:
    # Each type keeps an unconditional load-time check. Share failure handling
    # instead of embedding the generated expression and file path at each site.
    result.add "from std/assertions as " & assertions_alias & " import nil\n\n"
    result.add "proc " & check_abi &
      "(matches: bool; typeName, reason: cstring) {.noinline.} =\n" &
      "  if not matches:\n" &
      "    " & assertions_alias &
      ".raiseAssert($typeName & \": \" & $reason)\n\n"
  let declarations = bindingImports(api)
  if declarations.len > 0:
    result.add "import " & declarations.join(", ") & "\n\n"
  let aliases = importAliases(api)
  var exportedTypes: seq[string]
  for typ in api.types:
    if typ.imported and typ.exported and not typ.privateContractType:
      let moduleName = aliases[typ.importModule]
      let exportedType = moduleName & "." & nimIdentifier(typ.name)
      if exportedType notin exportedTypes:
        exportedTypes.add exportedType
  for exportedType in exportedTypes:
    result.add "export " & exportedType & "\n"
  if exportedTypes.len > 0:
    result.add "\n"
  result.add "const nativeLibrary*"
  if libraryNameStrdefine:
    result.add " {.strdefine.}"
  result.add " = " & libraryName.escape & "\n\n"
  result.add generateTypes(api, names, exportPrivateContractTypes)
  result.add generateStaticChecks(api, names)
  result.add "proc nativeNimMain() {.cdecl, importc: " & api.initSymbol.escape &
    ", dynlib: nativeLibrary.}\n\n"
  result.add "nativeNimMain()\n"
  if has_shared_refs:
    # Nim 2's static type metadata carries the same inheritance display used
    # by `of`. Inspecting metadata avoids allocating or destroying a dummy
    # object with potentially non-default resource invariants.
    result.add nativeTypeInfoDeclarations
    result.add """
proc binnySameTypeIdentity(x, y: ptr BinnyTypeInfo): bool =
  if x.isNil or y.isNil or x.depth < 0 or x.depth != y.depth or
      x.display.isNil or y.display.isNil:
    return false
  for i in 0 .. int(x.depth):
    if x.display[i] != y.display[i]: return false
  true
"""
  template abiCheck(typ: NativeType; indent, condition, reason: string): string =
    indent & check_abi & "(" & condition & ", " & typ.name.escape & ", " &
      reason.escape & ")\n"

  # A pushed nimcall would also override nested closure iterator types.
  result.add "\n{.push dynlib: nativeLibrary.}\n"

  for typ in api.types:
    if typ.sharedRootRef:
      let name = names[typ.nifSymbol]
      let payload = "typeof(default(" & name & ")[])"
      let prefix = typ.sharedHookPrefix
      result.add "proc " & prefix & "RefAbi(): int {.importc.}\n"
      result.add "proc " & prefix & "Size(): int {.importc.}\n"
      result.add "proc " & prefix & "Alignment(): int {.importc.}\n"
      result.add "proc " & prefix & "PayloadSize(): int {.importc.}\n"
      result.add "proc " & prefix & "PayloadAlignment(): int {.importc.}\n"
      result.add "proc " & prefix & "TypeInfo(): ptr BinnyTypeInfo {.importc.}\n"
      result.add abiCheck(typ, "", prefix & "RefAbi() == " & rootRefAbiExpression,
        "shared subclassable references require matching producer and consumer Nim and ARC configurations")
      result.add abiCheck(typ, "", prefix & "Size() == sizeof(" & name & ")",
        "incompatible reference size")
      result.add abiCheck(typ, "", prefix & "Alignment() == alignof(" & name & ")",
        "incompatible reference alignment")
      result.add abiCheck(typ, "", prefix & "PayloadSize() == sizeof(" & payload & ")",
        "incompatible payload size")
      result.add abiCheck(typ, "", prefix & "PayloadAlignment() == alignof(" & payload & ")",
        "incompatible payload alignment")
      result.add "block:\n"
      result.add "  let localInfo = binnyTypeInfo(default(" & payload & "))\n"
      result.add "  when compileOption(\"experimental\", \"vtables\"):\n"
      result.add "    proc " & prefix & "VTableOffset(): int {.importc.}\n"
      result.add abiCheck(typ, "    ", prefix & "VTableOffset() == binnyVTableOffset(localInfo)",
        "incompatible Nim virtual method table layout")
      result.add abiCheck(typ, "  ", "binnySameTypeIdentity(" & prefix & "TypeInfo(), localInfo)",
        "shared subclassable reference has incompatible Nim type identity")
      continue
    if not typ.opaque:
      continue
    let storage = names[typ.nifSymbol]
    let prefix = typ.opaqueHookPrefix
    if typ.opaqueRootRef:
      result.add "proc " & prefix & "RefAbi(): int {.importc.}\n"
      result.add "proc " & prefix & "Size(): int {.importc.}\n"
      result.add "proc " & prefix & "Alignment(): int {.importc.}\n"
      result.add abiCheck(typ, "", prefix & "RefAbi() == " & rootRefAbiExpression,
        "opaque references require matching producer and consumer Nim and ARC configurations")
      result.add abiCheck(typ, "", prefix & "Size() == sizeof(" & storage & ")",
        "incompatible reference size")
      result.add abiCheck(typ, "", prefix & "Alignment() == alignof(" & storage & ")",
        "incompatible reference alignment")
      continue
    let hookSuffix = if typ.opaqueRef: "Handle" else: ""
    if typ.opaqueRef:
      result.add "proc " & prefix & "HandleAbi(): int {.importc.}\n"
      result.add abiCheck(typ, "", prefix & "HandleAbi() == " & rootRefAbiExpression,
        "opaque references require matching producer and consumer Nim and ARC configurations")
    result.add "\nproc " & prefix & "Destroy" & hookSuffix & "(value: pointer) {.importc.}\n"
    result.add "proc " & prefix & "Copy" & hookSuffix & "(dest, source: pointer) {.importc.}\n"
    result.add "proc " & prefix & "Size(): int {.importc.}\n"
    result.add "proc " & prefix & "Alignment(): int {.importc.}\n"
    result.add "{.pop.}\n"
    result.add "proc `=destroy`(value: var " & storage & ") =\n"
    result.add "  " & prefix & "Destroy" & hookSuffix & "(addr value)\n"
    result.add "proc `=copy`(dest: var " & storage & "; source: " & storage & ") =\n"
    result.add "  " & prefix & "Copy" & hookSuffix & "(addr dest, unsafeAddr source)\n"
    if typ.opaqueRef:
      # Nim treats the default sink for a distinct pointer as a plain store.
      result.add "proc `=dup`(source: " & storage & "): " & storage & " =\n"
      result.add "  " & prefix & "CopyHandle(addr result, unsafeAddr source)\n"
      result.add "proc `=sink`(dest: var " & storage & "; source: " & storage & ") =\n"
      result.add "  " & prefix & "DestroyHandle(addr dest)\n"
      result.add "  cast[ptr pointer](addr dest)[] = pointer(source)\n"
    result.add "\n{.push dynlib: nativeLibrary.}\n"
    result.add abiCheck(typ, "", "sizeof(" & storage & ") == " & prefix & "Size()",
      "incompatible storage size")
    result.add abiCheck(typ, "", "alignof(" & storage & ") == " & prefix & "Alignment()",
      "incompatible storage alignment")

  for hook in api.hooks:
    let procInfo = hook.procInfo
    let returnDecl = returnDeclaration(procInfo, names)
    let formals = params(procInfo, names)
    if hook.status == nhCustom:
      result.add "\nproc " & nimIdentifier(hook.kind) & "(" & formals & ")" & returnDecl &
        " {.importc: " & procInfo.cSymbol.escape & ".}\n"
    else:
      result.add "\nproc " & nimIdentifier(hook.kind) & "(" & formals & ")" & returnDecl &
        " {.error.}\n"

  result.add "\n{.pop.}\n"
  if includeOpaqueRefHelpers:
    result.add generateOpaqueRefHelpers(api, names, api.types)

proc generateRoutineDeclarations*(
    api: NativeApi, names: Table[string, string], sharedApi = NativeApi(),
    include_system_import = true,
): string =
  var context: DefaultRenderContext
  let allRoutines = if sharedApi.procs.len > 0 or sharedApi.types.len > 0: sharedApi else: api
  context.reservedNames = allRoutines.moduleNames
  let system_alias = allRoutines.moduleAlias("system")
  if include_system_import:
    result.add allRoutines.systemImport
  for routine in allRoutines.procs:
    if not routine.iteratorRoutine and not routine.borrowedRoutine and
        routine.returnTypeSymbol.len > 0:
      context.eligibleRoutines[routine.nifSymbol] = routine
  let nilOverloads = explicitNilOverloads(allRoutines, names)
  # Preserve explicit producer comparison operators, including non-boolean
  # overloads, without suppressing warnings in importing modules.
  let comparisonWarningGuard = "\nwhen " & system_alias & ".`<=`((2, 4), (" &
    system_alias & ".NimMajor, " & system_alias & ".NimMinor)):\n"
  result.add comparisonWarningGuard & "  {.push warning[InvalidCmpOp]: off.}\n"

  var defaults = newSeq[seq[string]](api.procs.len)
  for index, routine in api.procs:
    for param in routine.params:
      let imports = context.imports.len
      let dependencies = context.routines.len
      let rendered = renderDefault(param.defaultExpr, names, context)
      if rendered.len == 0:
        context.imports.setLen(imports)
        context.routines.setLen(dependencies)
      defaults[index].add rendered
  for index, path in context.imports:
    result.add "\nfrom " & path & " as " &
      context.reservedNames.moduleAlias("binnyDefaultImport" & $index) & " import nil\n"

  for index, procInfo in api.procs:
    if procInfo.iteratorRoutine:
      var formals = params(procInfo, names)
      if not procInfo.closureEnv:
        if formals.len > 0: formals.add "; "
        formals.add iteratorLocalName(procInfo, "binnyStop") & ": bool"
      result.add "type BinnyIterator" & $index & " = iterator(" & formals &
        ")" & returnDeclaration(procInfo, names) & " {.closure.}\n\n"
  for index, symbol in context.routines:
    let routine = context.eligibleRoutines[symbol]
    if routine.mayRaise:
      result.add "\nproc binnyDefaultProc" & $index & "(" & params(routine, names) & ")" &
        returnDeclaration(routine, names) & "\n"
  result.add "\n{.push dynlib: nativeLibrary.}\n"
  for index, symbol in context.routines:
    let routine = context.eligibleRoutines[symbol]
    let helper = if routine.mayRaise: "binnyDefaultNativeProc" else: "binnyDefaultProc"
    result.add "\nproc " & helper & $index & "(" & params(routine, names) & ")" &
      returnDeclaration(routine, names) & " {.importc: " & routine.cSymbol.escape & ".}\n"
  let hasRaisingProcs = api.procs.anyIt(it.mayRaise) or
    context.routines.anyIt(context.eligibleRoutines[it].mayRaise)
  if hasRaisingProcs:
    if api.exceptionBridgeSymbol.len == 0:
      raise newException(
        NativeArtifactError,
        "raising native exports have no producer exception bridge",
      )
    result.add "\nproc binnyTakePendingException(): ref CatchableError {.importc: " &
      api.exceptionBridgeSymbol.escape & ".}\n"

  for index, procInfo in api.procs:
    let returnDecl = returnDeclaration(procInfo, names)
    if procInfo.borrowedRoutine:
      discard # Borrowing declarations must be outside the pushed dynlib pragma.
    elif procInfo.iteratorRoutine:
      let factory = "binnyIteratorFactory" & $index
      result.add "\nproc " & factory & "(): BinnyIterator" & $index &
        " {.importc: " & procInfo.cSymbol.escape & ".}\n"
    elif procInfo.mayRaise:
      result.add "\nproc binnyNativeProc" & $index & "(" & params(procInfo, names) & ")" & returnDecl
      result.add " {.importc: " & procInfo.cSymbol.escape & ".}\n"
    else:
      let formals = params(procInfo, names, includeDefaults = true, defaults = defaults[index],
        system_alias = system_alias)
      result.add "\nproc " & nimIdentifier(procInfo.name) & "*(" & formals & ")" & returnDecl
      result.add " {.importc: " & procInfo.cSymbol.escape
      if procInfo.discardable:
        result.add ", discardable"
      result.add ".}\n"
  result.add "\n{.pop.}\n"
  for procInfo in api.procs:
    if procInfo.borrowedRoutine:
      result.add "\nproc " & nimIdentifier(procInfo.name) & "*(" &
        params(procInfo, names) & ")" & returnDeclaration(procInfo, names) & " {.borrow.}\n"
  if hasRaisingProcs:
    result.add "\nproc binnyCheckPendingException() =\n"
    result.add "  let error = binnyTakePendingException()\n"
    result.add "  if error != nil:\n    raise error\n"
  for index, symbol in context.routines:
    let routine = context.eligibleRoutines[symbol]
    if routine.mayRaise:
      result.add "\nproc binnyDefaultProc" & $index & "(" & params(routine, names) & ")" &
        returnDeclaration(routine, names) & " =\n"
      let invocation = "binnyDefaultNativeProc" & $index & "(" & routine.arguments & ")"
      if routine.returnByVar or routine.returnByLent:
        let value = iteratorLocalName(routine, "binnyResult")
        result.add "  let " & value & " = " &
          (if routine.returnByVar: "addr " else: "unsafeAddr ") & invocation & "\n"
        result.add "  binnyCheckPendingException()\n"
        result.add "  result = " & value & "[]\n"
      else:
        result.add "  result = " & invocation & "\n"
        result.add "  binnyCheckPendingException()\n"
  for index, procInfo in api.procs:
    if procInfo.mayRaise and not procInfo.iteratorRoutine:
      let returnDecl = returnDeclaration(procInfo, names)
      let formals = params(procInfo, names, includeDefaults = true, defaults = defaults[index],
        system_alias = system_alias)
      result.add "\nproc " & nimIdentifier(procInfo.name) & "*(" & formals & ")" & returnDecl
      if procInfo.discardable:
        result.add " {.discardable.}"
      result.add " =\n"
      let invocation = "binnyNativeProc" & $index & "(" & procInfo.arguments & ")"
      if procInfo.returnByVar or procInfo.returnByLent:
        let value = iteratorLocalName(procInfo, "binnyResult")
        result.add "  let " & value & " = " &
          (if procInfo.returnByVar: "addr " else: "unsafeAddr ") & invocation & "\n"
        result.add "  binnyCheckPendingException()\n"
        result.add "  result = " & value & "[]\n"
      elif returnDecl.len == 0:
        result.add "  " & invocation & "\n"
      else:
        result.add "  result = " & invocation & "\n"
      if not procInfo.returnByVar and not procInfo.returnByLent:
        result.add "  binnyCheckPendingException()\n"
    elif procInfo.iteratorRoutine:
      let return_decl = returnDeclaration(procInfo, names)
      let state = iteratorLocalName(procInfo, "binnyIterator")
      let value = iteratorLocalName(procInfo, "binnyValue")
      var arguments = procInfo.params.mapIt(nimIdentifier(it.name)).join(", ")
      let formals = params(procInfo, names, includeDefaults = true, defaults = defaults[index],
        system_alias = system_alias)
      result.add "\niterator " & nimIdentifier(procInfo.name) & "*(" & formals & ")" & return_decl
      if procInfo.closureEnv:
        result.add " {.closure.}"
      result.add " =\n  let " & state & " = binnyIteratorFactory" & $index & "()\n"
      if not procInfo.closureEnv:
        if arguments.len > 0: arguments.add ", "
        # Resume once with cancellation to unwind the producer's inline loop,
        # including its defer/finally blocks, when the consumer exits early.
        result.add "  try:\n    for " & value & " in " & state & "(" & arguments & "false):\n"
        if procInfo.mayRaise:
          result.add "      binnyCheckPendingException()\n"
        result.add "      yield " & value & "\n"
        if procInfo.mayRaise:
          result.add "    binnyCheckPendingException()\n"
        result.add "  finally:\n    if not finished(" & state & "):\n"
        result.add "      discard " & state & "(" & arguments & "true)\n"
        if procInfo.mayRaise:
          result.add "      binnyCheckPendingException()\n"
      elif return_decl.len == 0:
        result.add "  while true:\n    " & state & "(" & arguments & ")\n"
        if procInfo.mayRaise:
          result.add "    binnyCheckPendingException()\n"
        result.add "    if finished(" & state & "): break\n    yield\n"
      else:
        result.add "  for " & value & " in " & state & "(" & arguments & "):\n"
        if procInfo.mayRaise:
          result.add "    binnyCheckPendingException()\n"
        result.add "    yield " & value & "\n"
        if procInfo.mayRaise:
          result.add "  binnyCheckPendingException()\n"

  for index, routine in api.procs:
    for positions in nilOverloads.getOrDefault(routine.nifSymbol):
      # Give each variant one required nil so omission still picks the regular binding.
      let name = nimIdentifier(routine.name)
      let formals = params(routine, names, includeDefaults = true, defaults = defaults[index],
        nilParams = positions, system_alias = system_alias)
      var arguments = routine.params.mapIt(nimIdentifier(it.name))
      for offset, position in positions:
        let typeName = nimType(routine.params[position].typeSymbol, names)
        let defaultValue = system_alias & ".default(" & typeName & ")"
        if offset == 0:
          arguments[position] = defaultValue
        else:
          let argument = arguments[position]
          arguments[position] = "(when " & argument & " is typeof(nil): " & defaultValue &
            " else: " & argument & ")"
      result.add "\nproc " & name & "*(" & formals & ")" & returnDeclaration(routine, names)
      result.add " {.inline"
      if routine.discardable:
        result.add ", discardable"
      result.add ".} =\n  " & name & "(" & arguments.join(", ") & ")\n"
  result.add comparisonWarningGuard & "  {.pop.}\n"

proc generateNativeModule*(
    api: NativeApi, libraryOverride = "", libraryNameStrdefine = false
): string =
  result = generateBindingRuntime(api, libraryOverride, libraryNameStrdefine)
  let names = typeNames(api, qualifyImports = api.types.anyIt(it.standIn))
  result.add generateRoutineDeclarations(api, names, include_system_import = false)
