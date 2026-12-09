import std/[algorithm, math, os, sequtils, sets, strutils, tables]
import ./nif/[bif, nifcoreparse, nifqueries]
import exportconfig
import genericexports
import model
import publicdeclarations
import staticlib
import "$nim"/compiler/[astdef, idents]

type
  NativeBifError* = object of ValueError

  AbiProcEntry = object
    borrowedRoutine: bool
    genericOrigin: string
    nifSymbol: string
    cSymbol: string
    returnTypeSymbol: string
    resolvedReturnTypeSymbol: string
    returnLowering: NativeLoweringMode
    mayRaise: bool
    params: seq[NativeParam]

  AbiHookEntry = object
    typeSymbol: string
    kind: string
    nifSymbol: string
    cSymbol: string
    status: NativeHookStatus

  BifModule = object
    identity: string
    name: string
    sourcePath: string
    bifPath: string

  BifNativeDescription = object
    libraryName: string
    initSymbol: string
    modules: seq[BifModule]
    types: seq[AbiTypeEntry]
    hooks: seq[AbiHookEntry]
    procs: seq[AbiProcEntry]
    applicationModules: seq[string]

  AbiTypeEntry = object
    typeSymbol: string
    semanticTypeSymbol: string
    instantiatedTypeSymbol: string
    kind: string
    size: int64
    alignment: int64
    layoutFingerprint: string
    inheritable: bool
    packed: bool
    union: bool
    baseTypeSymbol: string
    indexTypeSymbol: string
    elementTypeSymbol: string
    ## Conversion routine named by ``varargs[T, conversion]``.
    varargsConverter: string
    genericTypeSymbol: string
    genericArguments: seq[string]
    arrayLength: int64
    rangeLow, rangeHigh: string
    enumValues: seq[NativeEnumValue]
    record: seq[NativeRecordPart]
    procInfo: NativeProc

  PreferredTypeAlias = object
    nifSymbol: string
    name: string
    kind: string
    elementSymbol: string
    layoutSymbol: string

  NativeDefaultContext = object
    imports: Table[string, string]
    routines: Table[string, bool]
    enums: Table[string, string]
    systemInstances: Table[string, string]
    systemModule: string

proc fail(message: string) {.noinline, noreturn.} =
  raise newException(NativeBifError, message)

func standInModulePlaceholder*(source: string): string =
  ## Marks an import that the binding writer replaces with a generated stand-in.
  standInModulePrefix & source

func symbolBase(symbol: string): string =
  let dot = symbol.find('.')
  if dot < 0:
    symbol
  else:
    symbol[0 ..< dot]

func symbolModule(symbol: string): string =
  let dot = symbol.rfind('.')
  if dot < 0 or dot == symbol.high:
    ""
  else:
    symbol[dot + 1 .. ^1]

func typeOrdinal(symbol: string): int =
  if not symbol.startsWith("`t"):
    return -1
  let separator = symbol.find('.', 2)
  if separator < 0 or separator == 2:
    return -1
  for character in symbol[2 ..< separator]:
    if character notin {'0' .. '9'}:
      return -1
  result = parseInt(symbol[2 ..< separator])

func fieldName(symbol: string): string =
  result = symbolBase(symbol)
  let suffix = result.find("`f")
  if suffix >= 0:
    result.setLen(suffix)

proc bifField(node: Cursor): NativeField =
  var children = node.childCursor()
  if children.hasMore and children.kind == SymbolDef:
    result.name = children.symName.fieldName
    children.skip

  var sawMarker = false
  var sawMagic = false
  var sawFlags = false
  var integerIndex = 0
  while children.hasMore:
    case children.kind
    of TagLit:
      if children.tagName == "field":
        sawMarker = true
      elif children.tagName == "td" and result.typeSymbol.len == 0:
        let typeId = children.findChildKind(SymbolDef)
        if not typeId.cursorIsNil:
          result.typeSymbol = typeId.symName
    of Ident, Symbol:
      let value = if children.kind == Ident: children.strVal else: children.symName
      if sawMarker and not sawFlags:
        sawFlags = true
        result.exported = 'e' in value
        result.discriminant = 'd' in value
      elif sawMarker and result.typeSymbol.len == 0 and value.startsWith("`t"):
        result.typeSymbol = value
    of IntLit:
      if sawFlags:
        if integerIndex == 0:
          result.offset = children.intVal
        inc integerIndex
    of DotToken:
      if sawMarker:
        if not sawMagic:
          sawMagic = true
        elif not sawFlags:
          # Tuple fields can have no flags; their flag slot is still present.
          sawFlags = true
    else:
      discard
    children.skip
  result.size = -1
  result.alignment = -1

proc bifRecord(node: Cursor): seq[NativeRecordPart]

proc bifBranch(node: Cursor): NativeBranch =
  result.index = -1
  result.isElse = node.tagName == "else"
  result.record = bifRecord(node)
  var children = node.childCursor()
  while children.hasMore:
    if children.kind == TagLit:
      case children.tagName
      of "intlit":
        var selector = children.childCursor()
        while selector.hasMore:
          if selector.kind == IntLit:
            result.selectors.add $selector.intVal
            break
          selector.skip
      else:
        discard
    children.skip

proc bifRecord(node: Cursor): seq[NativeRecordPart] =
  var children = node.childCursor()
  while children.hasMore:
    if children.kind == TagLit:
      case children.tagName
      of "reclist":
        result.add bifRecord(children)
      of "sd":
        if not children.findChildTag("field").cursorIsNil:
          result.add NativeRecordPart(kind: nrField, field: bifField(children))
      of "reccase":
        var recordCase = NativeRecordPart(kind: nrCase)
        var fields = children.childCursor()
        while fields.hasMore:
          if fields.kind == TagLit:
            if fields.tagName == "sd" and not fields.findChildTag("field").cursorIsNil:
              recordCase.discriminant = bifField(fields)
              recordCase.discriminant.discriminant = true
            elif fields.tagName in ["of", "else"]:
              recordCase.branches.add bifBranch(fields)
          fields.skip
        if recordCase.discriminant.name.len > 0:
          result.add recordCase
      else:
        discard
    children.skip

proc bifEnum(node: Cursor): seq[NativeEnumValue] =
  let typeNode = node.findDescendantTag("type0")
  if not typeNode.cursorIsNil:
    let completeEnum = typeNode.findChildTag("enumty")
    if not completeEnum.cursorIsNil:
      return bifEnum(completeEnum)
  var nextOrdinal: int64
  var children = node.childCursor()
  while children.hasMore:
    case children.kind
    of Symbol:
      if not children.symName.startsWith("`t"):
        result.add NativeEnumValue(
          name: symbolBase(children.symName), nifSymbol: children.symName, ordinal: nextOrdinal
        )
        inc nextOrdinal
    of TagLit:
      if children.tagName == "efld":
        # Source form of `name = value`, `name = "display"` or both.
        var value = NativeEnumValue(ordinal: nextOrdinal)
        let name = children.findChildKind(Symbol)
        if not name.cursorIsNil:
          value.name = symbolBase(name.symName)
          value.nifSymbol = name.symName
          let ordinal = children.findDescendantTag("intlit")
          if not ordinal.cursorIsNil and not ordinal.findChildKind(IntLit).cursorIsNil:
            value.ordinal = ordinal.findChildKind(IntLit).intVal
          let display = children.findDescendantTag("strlit")
          if not display.cursorIsNil and not display.findChildKind(StrLit).cursorIsNil:
            value.display = display.findChildKind(StrLit).strVal
          result.add value
          nextOrdinal = value.ordinal + 1
      elif children.tagName == "sd" and not children.findChildTag("enumfield").cursorIsNil:
        var value = NativeEnumValue(ordinal: -1)
        var fields = children.childCursor()
        var sawMarker = false
        var hasOrdinal = false
        var integerIndex = 0
        while fields.hasMore:
          case fields.kind
          of SymbolDef:
            value.name = symbolBase(fields.symName)
            value.nifSymbol = fields.symName
          of TagLit:
            if fields.tagName == "enumfield":
              sawMarker = true
            elif fields.tagName == "strlit" and sawMarker:
              let display = fields.findChildKind(StrLit)
              if not display.cursorIsNil: value.display = display.strVal
          of IntLit:
            if sawMarker:
              if integerIndex == 1:
                value.ordinal = fields.intVal
                hasOrdinal = true
              inc integerIndex
          else:
            discard
          fields.skip
        if value.name.len > 0 and hasOrdinal:
          result.add value
          nextOrdinal = max(nextOrdinal, value.ordinal + 1)
    else:
      discard
    children.skip

proc bifRangeBounds(node: Cursor): tuple[low, high: string] =
  var bounds: seq[string]
  var children = node.childCursor()
  while children.hasMore:
    if children.kind == TagLit:
      var value = children.childCursor()
      var literal: string
      while value.hasMore:
        case value.kind
        of IntLit: literal = $value.intVal
        of UIntLit: literal = $value.uintVal & "'u64"
        of FloatLit: literal = $value.floatVal
        of CharLit: literal = $ord(value.charLit)
        else: discard
        value.skip
      if literal.len > 0:
        bounds.add literal
    children.skip
  if bounds.len == 2:
    result = (bounds[0], bounds[1])

proc bifRangeLength(node: Cursor): int64 =
  var bounds: seq[int64]
  var children = node.childCursor()
  while children.hasMore:
    if children.kind == TagLit and children.tagName in [
      "intlit", "int8lit", "int16lit", "int32lit", "int64lit", "charlit"
    ]:
      let value = children.findLastChildKind(IntLit)
      if not value.cursorIsNil:
        bounds.add value.intVal
      else:
        let character = children.findLastChildKind(CharLit)
        if not character.cursorIsNil:
          bounds.add ord(character.charLit).int64
    children.skip
  if bounds.len >= 2 and bounds[^1] >= bounds[^2]:
    let distance = uint64(bounds[^1]) - uint64(bounds[^2])
    if distance < uint64(high(int64)):
      result = int64(distance + 1)
    else:
      result = -1
  else:
    result = -1

proc parseParam(declaration: Cursor): NativeParam

type CompilerTypeContext = object
  types: Table[string, PType]
  parsed: Table[string, bool]
  typeNames: Table[pointer, string]
  symbols: Table[string, PSym]
  symbolNames: Table[pointer, string]
  moduleIds: Table[string, int32]
  nextModuleId: int32
  records: Table[string, seq[NativeRecordPart]]
  enumValues: Table[string, seq[NativeEnumValue]]
  rangeLengths: Table[string, int64]
  rangeBounds: Table[string, tuple[low, high: string]]
  procTypes: Table[string, NativeProc]
  varargsConverters: Table[string, string]
  parameterDeclarations: ptr Table[string, Cursor]

proc initCompilerTypeContext(): CompilerTypeContext =
  result.types = initTable[string, PType]()
  result.parsed = initTable[string, bool]()
  result.typeNames = initTable[pointer, string]()
  result.symbols = initTable[string, PSym]()
  result.symbolNames = initTable[pointer, string]()
  result.moduleIds = initTable[string, int32]()
  result.records = initTable[string, seq[NativeRecordPart]]()
  result.enumValues = initTable[string, seq[NativeEnumValue]]()
  result.rangeLengths = initTable[string, int64]()
  result.rangeBounds = initTable[string, tuple[low, high: string]]()
  result.procTypes = initTable[string, NativeProc]()
  result.varargsConverters = initTable[string, string]()
  result.nextModuleId = 1

proc compilerModuleId(context: var CompilerTypeContext, suffix: string): int32 =
  if suffix == "@sys":
    return -1
  if suffix in context.moduleIds:
    return context.moduleIds[suffix]
  result = context.nextModuleId
  inc context.nextModuleId
  context.moduleIds[suffix] = result

proc compilerTypeItemId(context: var CompilerTypeContext, symbol: string): ItemId =
  let firstDot = symbol.find('.', 2)
  if firstDot < 0:
    return itemId(-1, 0)
  let secondDot = symbol.find('.', firstDot + 1)
  if secondDot < 0:
    return itemId(-1, 0)
  let item = parseInt(symbol[firstDot + 1 ..< secondDot])
  let suffix = symbol[secondDot + 1 .. ^1]
  itemId(context.compilerModuleId(suffix), int32(item))

proc compilerTypeKind(symbol: string): TTypeKind =
  let ordinal = symbol.typeOrdinal
  if ordinal < 0 or ordinal > ord(high(TTypeKind)):
    fail("invalid Nim compiler type kind in BIF symbol: " & symbol)
  TTypeKind(ordinal)

proc compilerType(context: var CompilerTypeContext, symbol: string): PType =
  if symbol.len == 0 or not symbol.startsWith("`t"):
    return nil
  if symbol in context.types:
    return context.types[symbol]
  let kind = compilerTypeKind(symbol)
  let id = context.compilerTypeItemId(symbol)
  result = PType(
    itemId: id,
    kind: kind,
    state: Partial,
    bindingId: id,
    callConvImpl: ccNimCall,
    flagsImpl: {},
    sonsImpl: @[],
    sizeImpl: -1,
    alignImpl: -1,
    paddingAtEndImpl: 0,
  )
  context.types[symbol] = result
  context.typeNames[cast[pointer](result)] = symbol

proc compilerTypeSymbol(context: CompilerTypeContext, typ: PType): string =
  if typ != nil:
    result = context.typeNames.getOrDefault(cast[pointer](typ))

proc compilerFlags(value: string): TTypeFlags =
  ## This is the compact flag alphabet emitted by Nim's BIF writer. Keeping
  ## the compiler enum as the destination means the layout decisions below
  ## use the compiler's actual type flags instead of inspecting characters
  ## opportunistically in an otherwise untyped string.
  var index = 0
  while index < value.len:
    case value[index]
    of 'a':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfAcyclic
        inc index
      else:
        result.incl tfHasAsgn
    of 'b':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfByRef
        inc index
      else:
        result.incl tfByCopy
    of 'c':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfConceptMatchedTypeSym
        inc index
      elif index + 1 < value.len and value[index + 1] == '1':
        result.incl tfCovariant
        inc index
      elif index + 1 < value.len and value[index + 1] == '2':
        result.incl tfContravariant
        inc index
      elif index + 1 < value.len and value[index + 1] == '3':
        result.incl tfCheckedForDestructor
        inc index
      elif index + 1 < value.len and value[index + 1] == '4':
        result.incl tfCompleteStruct
        inc index
      else:
        result.incl tfCapturesEnv
    of 'd':
      result.incl tfBorrowDot
    of 'e':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfExplicit
        inc index
      elif index + 1 < value.len and value[index + 1] == '1':
        result.incl tfExplicitCallConv
        inc index
      elif index + 1 < value.len and value[index + 1] == '2':
        result.incl tfEffectSystemWorkaround
        inc index
      else:
        result.incl tfEnumHasHoles
    of 'f':
      result.incl tfFinal
    of 'g':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfGenericTypeParam
        inc index
      else:
        result.incl tfFromGeneric
    of 'h':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfHasGCedMem
        inc index
      elif index + 1 < value.len and value[index + 1] == '1':
        result.incl tfHasStatic
        inc index
      else:
        result.incl tfHasOwned
    of 'i':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfIterator
        inc index
      elif index + 1 < value.len and value[index + 1] == '1':
        result.incl tfImplicitTypeParam
        inc index
      elif index + 1 < value.len and value[index + 1] == '2':
        result.incl tfInferrableStatic
        inc index
      elif index + 1 < value.len and value[index + 1] == '3':
        result.incl tfIncompleteStruct
        inc index
      elif index + 1 < value.len and value[index + 1] == '4':
        result.incl tfIsConstructor
        inc index
      elif index + 1 < value.len and value[index + 1] == '5':
        result.incl tfIsOutParam
        inc index
      elif index + 1 < value.len and value[index + 1] == '6':
        result.incl tfImplicitStatic
        inc index
      else:
        result.incl tfInheritable
    of 'm':
      result.incl tfHasMeta
    of 'n':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfNotNil
        inc index
      elif index + 1 < value.len and value[index + 1] == '1':
        result.incl tfNeedsFullInit
        inc index
      else:
        result.incl tfNoSideEffect
    of 'o':
      result.incl tfRefsAnonObj
    of 'p':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfPacked
        inc index
      else:
        result.incl tfPartial
    of 'r':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfRetType
        inc index
      elif index + 1 < value.len and value[index + 1] == '1':
        result.incl tfRequiresInit
        inc index
      else:
        result.incl tfResolved
    of 's':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfSendable
        inc index
      else:
        result.incl tfShallow
    of 't':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfTriggersCompileTime
        inc index
      else:
        result.incl tfThread
    of 'u':
      result.incl tfUnresolved
    of 'v':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfVarIsPtr
        inc index
      else:
        result.incl tfVarargs
    of 'w':
      if index + 1 < value.len and value[index + 1] == '0':
        result.incl tfWeakCovariant
        inc index
      else:
        result.incl tfWildcard
    else:
      discard
    inc index

proc loadCompilerFlags(node: var Cursor): TTypeFlags =
  if node.kind == DotToken:
    skip node
  else:
    if node.kind != Ident:
      fail("Nim compiler type flags expected in BIF")
    result = compilerFlags(node.strVal)
    skip node

proc loadCompilerCallConv(node: var Cursor): TCallingConvention =
  if node.kind == DotToken:
    skip node
    return ccNimCall
  if node.kind != Ident:
    fail("Nim compiler calling convention expected in BIF")
  case node.strVal
  of "nimcall":
    result = ccNimCall
  of "stdcall":
    result = ccStdCall
  of "cdecl":
    result = ccCDecl
  of "safecall":
    result = ccSafeCall
  of "syscall":
    result = ccSysCall
  of "inline":
    result = ccInline
  of "noinline":
    result = ccNoInline
  of "fastcall":
    result = ccFastCall
  of "thiscall":
    result = ccThisCall
  of "closure":
    result = ccClosure
  of "noconv":
    result = ccNoConvention
  of "member":
    result = ccMember
  else:
    fail("unknown Nim compiler calling convention in BIF: " & node.strVal)
  skip node

proc loadCompilerInt(node: var Cursor): int64 =
  if node.kind != IntLit:
    fail("Nim compiler integer field expected in BIF")
  result = node.intVal
  skip node

func compilerCallConvName(callConv: TCallingConvention): string =
  case callConv
  of ccNimCall: "nimcall"
  of ccStdCall: "stdcall"
  of ccCDecl: "cdecl"
  of ccSafeCall: "safecall"
  of ccSysCall: "syscall"
  of ccInline: "inline"
  of ccNoInline: "noinline"
  of ccFastCall: "fastcall"
  of ccThisCall: "thiscall"
  of ccClosure: "closure"
  of ccNoConvention: "noconv"
  of ccMember: "member"

proc compilerProcInfo(
    context: CompilerTypeContext, symbol: string, typ: PType, node: Cursor
): NativeProc =
  result.name = symbolBase(symbol)
  result.nifSymbol = symbol
  result.callConv = compilerCallConvName(typ.callConvImpl)
  result.closureEnv = typ.callConvImpl == ccClosure
  result.iteratorRoutine = tfIterator in typ.flagsImpl
  result.varargs = tfVarargs in typ.flagsImpl
  result.mayRaise = node.routineCanRaise
  if typ.sonsImpl.len > 0:
    result.returnTypeSymbol = context.compilerTypeSymbol(typ.sonsImpl[0])
    result.returnByVar = typeOrdinal(result.returnTypeSymbol) == ord(tyVar)
    result.returnByLent = typeOrdinal(result.returnTypeSymbol) == ord(tyLent)
    result.returnLowering =
      if result.returnTypeSymbol.len == 0: nlVoid else: nlDirect

  # Formal parameters can be symbol references when the compiler has already
  # serialized their declarations, for example in the effect list.
  var children = node.childCursor()
  children.skip # Expression flags.
  children.skip # Result type.
  while children.hasMore:
    let declaration =
      if children.kind == Symbol and context.parameterDeclarations != nil:
        context.parameterDeclarations[].getOrDefault(children.symName)
      else:
        children
    if not declaration.cursorIsNil and declaration.tagIs("sd") and
        not declaration.findChildTag("param").cursorIsNil:
      result.params.add parseParam(declaration)
    elif children.kind == Symbol:
      result.unresolvedParams.add children.symName
    children.skip

proc compilerSymStub(context: var CompilerTypeContext, symbol: string): PSym =
  if symbol.len == 0:
    return nil
  if symbol in context.symbols:
    return context.symbols[symbol]
  result = PSym(kindImpl: skStub, state: Complete, name: PIdent(s: symbolBase(symbol)))
  context.symbols[symbol] = result
  context.symbolNames[cast[pointer](result)] = symbol

proc scanCompilerTypeDefs(context: var CompilerTypeContext, node: Cursor)

proc loadCompilerTypeDef(context: var CompilerTypeContext, node: var Cursor): PType

proc loadCompilerTypeRef(context: var CompilerTypeContext, node: var Cursor): PType =
  case node.kind
  of DotToken:
    skip node
  of Symbol:
    result = context.compilerType(node.symName)
    skip node
  of TagLit:
    if node.tagName != "td":
      fail("Nim compiler type definition expected in BIF, got " & node.tagName)
    result = context.loadCompilerTypeDef(node)
  else:
    fail("Nim compiler type reference expected in BIF")

proc scanCompilerTypeDefs(context: var CompilerTypeContext, node: Cursor) =
  if node.kind != TagLit:
    return
  if node.tagName == "td":
    var typeNode = node
    discard context.loadCompilerTypeDef(typeNode)
    return
  var children = node.childCursor()
  while children.hasMore:
    if children.kind == TagLit:
      context.scanCompilerTypeDefs(children)
    children.skip

proc loadCompilerBindingId(
    context: var CompilerTypeContext, node: var Cursor, current: ItemId
): ItemId =
  if node.kind == DotToken:
    skip node
    return current
  if node.kind != TagLit or node.tagName != "bid":
    fail("Nim compiler binding id expected in BIF")
  node.into:
    let item = int32(loadCompilerInt(node))
    var module = current.module
    if node.hasMore and node.kind == StrLit:
      module = context.compilerModuleId(node.strVal)
      skip node
    result = itemId(module, item)

proc loadCompilerSymbol(context: var CompilerTypeContext, node: var Cursor): PSym =
  case node.kind
  of DotToken:
    skip node
  of Symbol, SymbolDef:
    result = context.compilerSymStub(node.symName)
    skip node
  of TagLit:
    let symbolNode = node.findChildKind(SymbolDef)
    let symbol = if symbolNode.cursorIsNil: "" else: symbolNode.symName
    context.scanCompilerTypeDefs(node)
    skip node
    result = context.compilerSymStub(symbol)
  else:
    fail("Nim compiler symbol reference expected in BIF")

proc loadCompilerLoc(node: var Cursor) =
  for _ in 0 ..< 4:
    if not node.hasMore:
      fail("truncated Nim compiler type location in BIF")
    skip node

proc loadCompilerTypeDef(context: var CompilerTypeContext, node: var Cursor): PType =
  if node.kind != TagLit or node.tagName != "td":
    fail("Nim compiler type definition expected in BIF")
  let nameNode = node.findChildKind(SymbolDef)
  if nameNode.cursorIsNil:
    fail("Nim compiler type definition has no symbol in BIF")
  let name = nameNode.symName
  result = context.compilerType(name)
  if name in context.parsed:
    skip node
    return
  context.parsed[name] = true
  result.state = Complete

  var procNode: Cursor
  node.into:
    if node.kind != SymbolDef:
      fail("Nim compiler type definition has an invalid name in BIF")
    skip node
    if node.kind != DotToken:
      fail("Nim compiler type definition has an invalid visibility in BIF")
    skip node
    result.flagsImpl = loadCompilerFlags(node)
    result.callConvImpl = loadCompilerCallConv(node)
    result.sizeImpl = loadCompilerInt(node)
    result.alignImpl = int16(loadCompilerInt(node))
    result.paddingAtEndImpl = int16(loadCompilerInt(node))
    result.bindingId = context.loadCompilerBindingId(node, result.itemId)
    result.typeInstImpl = context.loadCompilerTypeRef(node)

    if node.kind == DotToken:
      skip node
    else:
      let nodeValue = node
      if result.kind == tyProc and nodeValue.tagName == "formalparams":
        procNode = nodeValue
      context.scanCompilerTypeDefs(nodeValue)
      if nodeValue.kind == TagLit:
        case nodeValue.tagName
        of "reclist":
          context.records[name] = bifRecord(nodeValue)
        of "enumty":
          context.enumValues[name] = bifEnum(nodeValue)
        of "range":
          context.rangeLengths[name] = bifRangeLength(nodeValue)
          context.rangeBounds[name] = bifRangeBounds(nodeValue)
        of "ident":
          # ``varargs[T, conversion]`` keeps the routine name for each call site.
          if result.kind == tyVarargs:
            let routine_name = nodeValue.findChildKind(Ident)
            if not routine_name.cursorIsNil:
              context.varargsConverters[name] = routine_name.strVal
        else:
          discard
      skip node

    result.ownerFieldImpl = context.loadCompilerSymbol(node)
    result.symImpl = context.loadCompilerSymbol(node)
    loadCompilerLoc(node)
    while node.hasMore:
      if node.kind == TagLit and node.tagName == "genericargs":
        node.into:
          while node.hasMore:
            result.sonsImpl.add context.loadCompilerTypeRef(node)
      else:
        result.sonsImpl.add context.loadCompilerTypeRef(node)
  if not procNode.cursorIsNil:
    context.procTypes[name] = context.compilerProcInfo(name, result, procNode)

proc compilerLayoutKind(kind: TTypeKind): string =
  case kind
  of tyBool: "bool"
  of tyChar: "char"
  of tyAlias: "alias"
  of tyGenericInvocation: "genericinvocation"
  of tyGenericBody: "genericbody"
  of tyGenericInst: "genericinstance"
  of tyDistinct: "distinct"
  of tyEnum: "enum"
  of tyArray: "array"
  of tyObject: "object"
  of tyTuple: "tuple"
  of tySet: "set"
  of tyRange: "range"
  of tyPtr: "pointer"
  of tyRef: "ref"
  of tyVar: "var"
  of tyOwned: "owned"
  of tyLent: "lent"
  of tySink: "sink"
  of tySequence: "sequence"
  of tyProc: "proc"
  of tyPointer: "pointer"
  of tyOpenArray: "openarray"
  of tyString: "string"
  of tyCstring: "cstring"
  of tyVarargs: "varargs"
  of tyUncheckedArray: "uncheckedarray"
  of tyInt: "int"
  of tyInt8: "int8"
  of tyInt16: "int16"
  of tyInt32: "int32"
  of tyInt64: "int64"
  of tyFloat: "float"
  of tyFloat32: "float32"
  of tyFloat64: "float64"
  of tyUInt: "uint"
  of tyUInt8: "uint8"
  of tyUInt16: "uint16"
  of tyUInt32: "uint32"
  of tyUInt64: "uint64"
  else: ""

proc compilerAbiLayout(
    context: CompilerTypeContext, symbol: string, typ: PType
): AbiTypeEntry =
  result.typeSymbol = symbol
  if typ.symImpl != nil:
    result.semanticTypeSymbol = context.symbolNames.getOrDefault(cast[pointer](typ.symImpl))
  result.kind = compilerLayoutKind(typ.kind)
  result.size = int64(typ.sizeImpl)
  result.alignment = int64(typ.alignImpl)
  result.arrayLength = -1
  result.inheritable = tfInheritable in typ.flagsImpl
  result.packed = tfPacked in typ.flagsImpl
  result.union = tfUnion in typ.flagsImpl
  result.record = context.records.getOrDefault(symbol)
  result.enumValues = context.enumValues.getOrDefault(symbol)
  result.procInfo = context.procTypes.getOrDefault(symbol)
  if symbol in context.rangeLengths:
    result.arrayLength = context.rangeLengths[symbol]
  if symbol in context.rangeBounds:
    let bounds = context.rangeBounds[symbol]
    result.rangeLow = bounds.low
    result.rangeHigh = bounds.high

  case typ.kind
  of tyGenericInst:
    if typ.sonsImpl.len >= 2:
      result.genericTypeSymbol = context.compilerTypeSymbol(typ.sonsImpl[0])
      for index in 1 ..< typ.sonsImpl.high:
        result.genericArguments.add context.compilerTypeSymbol(typ.sonsImpl[index])
    if typ.sonsImpl.len > 0:
      let actual = typ.sonsImpl[^1]
      if actual != nil:
        result.instantiatedTypeSymbol = context.compilerTypeSymbol(actual)
        let actualLayout =
          context.compilerAbiLayout(context.compilerTypeSymbol(actual), actual)
        result.kind = actualLayout.kind
        result.baseTypeSymbol = actualLayout.baseTypeSymbol
        result.indexTypeSymbol = actualLayout.indexTypeSymbol
        result.elementTypeSymbol = actualLayout.elementTypeSymbol
        result.procInfo = actualLayout.procInfo
        result.rangeLow = actualLayout.rangeLow
        result.rangeHigh = actualLayout.rangeHigh
        if result.size < 0:
          result.size = actualLayout.size
        if result.alignment < 0:
          result.alignment = actualLayout.alignment
        if result.arrayLength < 0:
          result.arrayLength = actualLayout.arrayLength
        if result.record.len == 0:
          result.record = actualLayout.record
        if result.enumValues.len == 0:
          result.enumValues = actualLayout.enumValues
  of tyRef, tyPtr:
    # ``ast.base`` uses ``sonsImpl[0]`` for pointer-like types.
    if typ.sonsImpl.len > 0:
      result.elementTypeSymbol = context.compilerTypeSymbol(typ.sonsImpl[0])
  of tyArray:
    # The compiler's ``indexType`` is son 0 and ``elementType`` is the last
    # son. Do not use the last two serialized type tokens: an array can carry
    # additional compiler bookkeeping sons.
    if typ.sonsImpl.len > 0:
      result.indexTypeSymbol = context.compilerTypeSymbol(typ.sonsImpl[0])
    if typ.sonsImpl.len > 1:
      result.elementTypeSymbol = context.compilerTypeSymbol(typ.sonsImpl[^1])
    if result.arrayLength < 0 and result.indexTypeSymbol in context.rangeLengths:
      result.arrayLength = context.rangeLengths[result.indexTypeSymbol]
  of tyObject:
    if typ.sonsImpl.len > 0:
      result.baseTypeSymbol = context.compilerTypeSymbol(typ.sonsImpl[0])
  of tyTuple:
    if result.record.len == 0:
      for index, child in typ.sonsImpl:
        result.record.add NativeRecordPart(
          kind: nrField,
          field: NativeField(
            name: "Field" & $index,
            typeSymbol: context.compilerTypeSymbol(child),
            offset: -1,
            size: -1,
            alignment: -1,
          ),
        )
  of tyAlias, tyDistinct, tyGenericBody, tyGenericInvocation, tyOpenArray, tyRange, tySequence,
      tySet, tyString, tyUncheckedArray, tyVar, tyVarargs, tyOwned, tyLent, tySink:
    # These compiler container/modifier types expose their payload as the
    # final son, matching ``ast.elementType``/``typeBodyImpl``.
    if typ.sonsImpl.len > 0:
      result.elementTypeSymbol = context.compilerTypeSymbol(typ.sonsImpl[^1])
    if typ.kind == tyVarargs:
      result.varargsConverter = context.varargsConverters.getOrDefault(symbol)
  else:
    discard

proc bifLayout(node: Cursor, parameters: ptr Table[string, Cursor] = nil): AbiTypeEntry =
  if node.kind != TagLit or node.tagName != "td":
    return
  var context = initCompilerTypeContext()
  context.parameterDeclarations = parameters
  var typeNode = node
  let typ = context.loadCompilerTypeDef(typeNode)
  if typ != nil:
    result = context.compilerAbiLayout(node.findChildKind(SymbolDef).symName, typ)

proc mergeLayout(layouts: var Table[string, AbiTypeEntry], layout: AbiTypeEntry) =
  if layout.typeSymbol.len == 0 or layout.kind.len == 0:
    return
  if layout.typeSymbol notin layouts:
    layouts[layout.typeSymbol] = layout
    return
  var merged = layouts[layout.typeSymbol]
  if merged.semanticTypeSymbol.len == 0:
    merged.semanticTypeSymbol = layout.semanticTypeSymbol
  if merged.instantiatedTypeSymbol.len == 0:
    merged.instantiatedTypeSymbol = layout.instantiatedTypeSymbol
  if merged.kind in ["genericinstance", "genericinvocation", "genericbody"] and
      layout.kind in
      ["alias", "object", "enum", "distinct", "array", "sequence", "set", "tuple",
       "openarray", "varargs", "ref", "pointer", "range", "proc", "uncheckedarray"]:
    merged.kind = layout.kind
  if merged.size < 0 and layout.size >= 0:
    merged.size = layout.size
  if merged.alignment < 0 and layout.alignment >= 0:
    merged.alignment = layout.alignment
  if merged.arrayLength < 0 and layout.arrayLength >= 0:
    merged.arrayLength = layout.arrayLength
  if merged.record.len == 0 and layout.record.len > 0:
    merged.record = layout.record
  if merged.enumValues.len == 0 and layout.enumValues.len > 0:
    merged.enumValues = layout.enumValues
  if merged.baseTypeSymbol.len == 0:
    merged.baseTypeSymbol = layout.baseTypeSymbol
  if merged.indexTypeSymbol.len == 0:
    merged.indexTypeSymbol = layout.indexTypeSymbol
  if merged.elementTypeSymbol.len == 0:
    merged.elementTypeSymbol = layout.elementTypeSymbol
  if merged.varargsConverter.len == 0:
    merged.varargsConverter = layout.varargsConverter
  if merged.procInfo.nifSymbol.len == 0:
    merged.procInfo = layout.procInfo
  if merged.genericTypeSymbol.len == 0:
    merged.genericTypeSymbol = layout.genericTypeSymbol
    merged.genericArguments = layout.genericArguments
  if merged.rangeLow.len == 0:
    merged.rangeLow = layout.rangeLow
    merged.rangeHigh = layout.rangeHigh
  if merged.procInfo.nifSymbol.len == 0:
    merged.procInfo = layout.procInfo
  merged.inheritable = merged.inheritable or layout.inheritable
  merged.packed = merged.packed or layout.packed
  merged.union = merged.union or layout.union
  layouts[layout.typeSymbol] = merged

proc collectBifLayouts(node: Cursor, layouts: var Table[string, AbiTypeEntry],
    parameters: ptr Table[string, Cursor]) =
  if node.kind != TagLit:
    return
  if node.tagName == "td":
    layouts.mergeLayout(bifLayout(node, parameters))
  var children = node.childCursor()
  while children.hasMore:
    if children.kind == TagLit:
      collectBifLayouts(children, layouts, parameters)
    children.skip

proc resolveRecordSelectors(
    record: var seq[NativeRecordPart], layouts: Table[string, AbiTypeEntry]
) =
  for part in record.mitems:
    if part.kind == nrCase:
      let enumSymbol = part.discriminant.typeSymbol
      for branch in part.branches.mitems:
        if enumSymbol in layouts:
          for selector in branch.selectors.mitems:
            for value in layouts[enumSymbol].enumValues:
              if selector == $value.ordinal:
                selector = value.name
                break
        resolveRecordSelectors(branch.record, layouts)

proc finalizeLayouts(layouts: var Table[string, AbiTypeEntry]) =
  # Each serialized typedef may refer to a realized generic body defined in a
  # different BIF. Resolve that exact link after all definitions have loaded;
  # a temporary per-typedef compiler context only has a partial body stub.
  var changed = true
  while changed:
    changed = false
    for symbol in toSeq(layouts.keys):
      let layout = layouts[symbol]
      if layout.instantiatedTypeSymbol notin layouts: continue
      var body = layouts[layout.instantiatedTypeSymbol]
      body.typeSymbol = symbol
      body.semanticTypeSymbol = "" # The instance retains its own nominal identity.
      body.instantiatedTypeSymbol = ""
      layouts.mergeLayout(body)
      if layouts[symbol] != layout: changed = true
  for layout in layouts.mvalues:
    resolveRecordSelectors(layout.record, layouts)
    for part in layout.record.mitems:
      if part.kind == nrField and part.field.typeSymbol in layouts:
        let fieldType = layouts[part.field.typeSymbol]
        part.field.size = fieldType.size
        part.field.alignment = fieldType.alignment

proc isDiscardable(declaration: Cursor): bool =
  var fields = declaration.childCursor()
  # The symbol flags follow its name, visibility, kind, and magic.
  for _ in 0..<4:
    if not fields.hasMore:
      return
    fields.skip
  # The compiler encodes sfDiscardable as d2 in this flag string.
  result = fields.hasMore and fields.kind == Ident and "d2" in fields.strVal

proc parseNativeType(
    declaration: Cursor, nifSymbol: string, typ: var NativeType
): bool =
  typ.size = -1
  typ.alignment = -1
  typ.arrayLength = -1
  let sourceType = declaration.findChildTag("type0")
  if sourceType.cursorIsNil:
    return false
  if not sourceType.findChildTag("genericparams").cursorIsNil:
    # A generic declaration's fields still contain unbound parameters. Only
    # compiler-realized instances belong in the runtime ABI.
    return false

  let refType = sourceType.findChildTag("refty")
  let pointerType = sourceType.findChildTag("ptrty")
  let objectType = sourceType.findChildTag("objectty")
  let enumType = sourceType.findChildTag("enumty")
  let distinctType = sourceType.findChildTag("distinctty")
  let arrayType = sourceType.findChildTag("arrayty")
  let aliasType = sourceType.findChildTag("ht")
  let qualifiedAliasType = sourceType.findChildTag("dot")
  let instanceType = sourceType.findChildTag("at")
  let typeDesc = declaration.findChildTag("td")
  if not typeDesc.cursorIsNil:
    let declaredLayout = bifLayout(typeDesc)
    typ.size = declaredLayout.size
    typ.alignment = declaredLayout.alignment
  let rangeType =
    if typeDesc.cursorIsNil:
      default(Cursor)
    else:
      typeDesc.findChildTag("range")
  typ.name = symbolBase(nifSymbol)
  typ.nifSymbol = nifSymbol
  for typeNode in [refType, pointerType, objectType, enumType, distinctType, arrayType]:
    if not typeNode.cursorIsNil:
      let typeId = typeNode.findChildKind(Symbol)
      if not typeId.cursorIsNil:
        typ.typeId = typeId.symName
        break
  if typ.typeId.len == 0 or not rangeType.cursorIsNil:
    if not typeDesc.cursorIsNil:
      let typeId = typeDesc.findChildKind(SymbolDef)
      if not typeId.cursorIsNil:
        typ.typeId = typeId.symName
  if typ.typeId.len == 0:
    return false
  if not refType.cursorIsNil:
    let payload = refType.findChildTag("objectty")
    typ.kind = if payload.cursorIsNil: ntRef else: ntRefObject
  elif not pointerType.cursorIsNil:
    typ.kind = ntPointer
    typ.anonymousObjectPointer = not pointerType.findChildTag("objectty").cursorIsNil
  elif not objectType.cursorIsNil:
    typ.kind = ntObject
  elif not enumType.cursorIsNil:
    typ.kind = ntEnum
  elif not distinctType.cursorIsNil:
    typ.kind = ntDistinct
  elif not arrayType.cursorIsNil:
    typ.kind = ntArray
  elif not rangeType.cursorIsNil:
    typ.kind = ntRange
  elif not aliasType.cursorIsNil:
    let elementType = aliasType.findLastChildKind(Symbol)
    if elementType.cursorIsNil:
      return false
    typ.kind = ntAlias
    typ.elementTypeSymbol = elementType.symName
  elif not qualifiedAliasType.cursorIsNil:
    # A module-qualified alias stores its target type in the typed dot node.
    let target = qualifiedAliasType.findChildKind(Symbol)
    if target.cursorIsNil or target.symName == typ.typeId:
      return false
    typ.kind = ntAlias
    typ.elementTypeSymbol = target.symName
  elif not instanceType.cursorIsNil:
    typ.kind = ntAlias
    typ.elementTypeSymbol = typ.typeId
    let indexTypeNode = instanceType.findChildTag("ht")
    if not indexTypeNode.cursorIsNil:
      let indexType = indexTypeNode.findLastChildKind(Symbol)
      if not indexType.cursorIsNil:
        typ.indexTypeSymbol = indexType.symName
  elif not typeDesc.cursorIsNil and
      typeOrdinal(typeDesc.findChildKind(SymbolDef).symName) == ord(tyAlias):
    let target = typeDesc.lastCompilerTypeSon
    if target.len == 0:
      return false
    typ.kind = ntAlias
    typ.elementTypeSymbol = target
  else:
    return false
  result = true

proc parsePreferredTypeAlias(
    declaration: Cursor, nifSymbol: string
): PreferredTypeAlias =
  let sourceType = declaration.findChildTag("type0")
  if sourceType.cursorIsNil:
    return
  let instanceType = sourceType.findChildTag("at")
  if instanceType.cursorIsNil:
    return

  var symbols: seq[string]
  var children = instanceType.childCursor()
  while children.hasMore:
    if children.kind == Symbol:
      symbols.add children.symName
    elif children.kind notin {DotToken, TagLit}:
      return
    children.skip
  if symbols.len < 2:
    return

  case symbolBase(symbols[1])
  of "seq":
    if symbols.len != 3:
      return
    result.kind = "sequence"
  of "set":
    if symbols.len != 3:
      return
    result.kind = "set"
  else:
    result.layoutSymbol = symbols[0]
  result.nifSymbol = nifSymbol
  result.name = symbolBase(nifSymbol)
  if result.kind.len > 0:
    result.elementSymbol = symbols[2]

proc parseParam(declaration: Cursor): NativeParam =
  let name = declaration.findChildKind(SymbolDef)
  if not name.cursorIsNil:
    result.nifSymbol = name.symName
    result.name = symbolBase(result.nifSymbol)
  let metadata = declaration.findChildTag("param")
  if metadata.cursorIsNil:
    fail("missing parameter metadata for " & result.name)
  let typeDesc = declaration.findChildTag("td")
  if not typeDesc.cursorIsNil:
    let typeIdNode = typeDesc.findChildKind(SymbolDef)
    let typeId = if typeIdNode.cursorIsNil: "" else: typeIdNode.symName
    let modifierKind = typeOrdinal(typeId)
    if modifierKind in [ord(tyVar), ord(tySink), ord(tyOwned), ord(tyLent)]:
      result.byVar = modifierKind == ord(tyVar)
      result.bySink = modifierKind == ord(tySink)
    result.typeSymbol = typeId
  else:
    let typeSymbol = declaration.findChildKind(Symbol)
    if not typeSymbol.cursorIsNil:
      result.typeSymbol = typeSymbol.symName
  if result.typeSymbol.len == 0:
    fail("native ABI only supports value parameters: " & result.name)

proc readParamDefault(
    value: Cursor, layouts: Table[string, AbiTypeEntry], param: var NativeParam
) =
  # Only emit expressions whose meaning is available from the ABI signature.
  # Calls and references to producer state need an explicit client API.
  if not value.hasMore:
    return
  let ordinal = typeOrdinal(param.typeSymbol)
  if value.kind == Symbol:
    let member = symbolBase(value.symName)
    case ordinal
    of ord(tyBool):
      if member in ["true", "false"] and
          symbolModule(value.symName) == symbolModule(param.typeSymbol):
        param.defaultValue = member
    of ord(tyEnum):
      let layout = layouts.getOrDefault(param.typeSymbol)
      if layout.enumValues.anyIt(it.nifSymbol == value.symName):
        param.defaultValue = member
        param.defaultIsEnum = true
    else:
      discard
  elif value.tagIs("strlit") and ordinal in [ord(tyString), ord(tyCString)]:
    let literal = value.findChildKind(StrLit)
    if not literal.cursorIsNil:
      param.defaultValue = literal.strVal.escape
  elif value.tagIs("intlit") and ordinal in ord(tyInt) .. ord(tyInt64):
    let literal = value.findChildKind(IntLit)
    if not literal.cursorIsNil:
      param.defaultValue = $literal.intVal

proc defaultSymbol(node: Cursor): string =
  if node.kind == Symbol:
    result = node.symName
  elif node.tagIs("sd"):
    let symbol = node.findChildKind(SymbolDef)
    if not symbol.cursorIsNil:
      result = symbol.symName

proc defaultRoutineOrigin(node: Cursor, context: NativeDefaultContext): string =
  if node.tagIs("sd"):
    result = node.instantiatedFrom()
  if result.len == 0:
    let symbol = defaultSymbol(node)
    result = context.systemInstances.getOrDefault(symbol, symbol)

proc readDefaultExpr(
    value: Cursor, context: NativeDefaultContext, layouts: Table[string, AbiTypeEntry]
): NativeDefault =
  if not value.hasMore:
    return
  if value.tagIs("nflags"):
    var expression = value.childCursor()
    expression.skip # Flags wrap symbols without an expression type slot.
    return readDefaultExpr(expression, context, layouts)
  if value.kind == Symbol or value.tagIs("sd"):
    let symbol = defaultSymbol(value)
    let name = symbolBase(symbol)
    if symbolModule(symbol) == context.systemModule and name in ["true", "false"]:
      return NativeDefault(kind: ndLiteral, value: name)
    if symbol in context.enums:
      return NativeDefault(kind: ndEnum, value: name, typeSymbol: context.enums[symbol])
    if symbol in context.imports:
      return NativeDefault(kind: ndImport, value: name, importModule: context.imports[symbol])
    return
  if value.kind != TagLit:
    return

  var parts = value.childCursor()
  if not parts.hasMore:
    return
  parts.skip # Expression flags.
  if not parts.hasMore:
    return
  let typeSymbol =
    if parts.kind == Symbol: parts.symName
    elif parts.tagIs("td"): parts.findChildKind(SymbolDef).symName
    else: ""
  parts.skip

  case value.tagName
  of "nil":
    result = NativeDefault(kind: ndLiteral, value: "nil")
  of "strlit":
    if parts.hasMore and parts.kind == StrLit:
      let literal = NativeDefault(kind: ndLiteral, value: parts.strVal.escape)
      if typeOrdinal(typeSymbol) == ord(tyCString):
        result = NativeDefault(kind: ndCast, typeSymbol: typeSymbol, children: @[literal])
      else:
        result = literal
  of "intlit", "int8lit", "int16lit", "int32lit", "int64lit",
      "uintlit", "uint8lit", "uint16lit", "uint32lit", "uint64lit", "charlit",
      "floatlit", "float32lit", "float64lit":
    if not parts.hasMore or typeSymbol.len == 0:
      return
    var literal: string
    var literal_kind = ndLiteral
    case parts.kind
    of IntLit:
      if typeOrdinal(typeSymbol) == ord(tyBool):
        return NativeDefault(kind: ndLiteral, value: $(parts.intVal != 0))
      if typeOrdinal(typeSymbol) == ord(tyEnum):
        for member in layouts.getOrDefault(typeSymbol).enumValues:
          if member.ordinal == parts.intVal:
            return NativeDefault(kind: ndEnum, value: member.name, typeSymbol: typeSymbol)
        return
      literal = $parts.intVal
    of UIntLit:
      literal = $parts.uintVal & "'u64"
    of CharLit:
      literal = $ord(parts.charLit)
    of FloatLit:
      literal = case classify(parts.floatVal)
        of fcNan: "NaN"
        of fcInf: "Inf"
        of fcNegInf: "NegInf"
        else: $parts.floatVal
      if classify(parts.floatVal) in {fcNan, fcInf, fcNegInf}:
        literal_kind = ndSystem
    else:
      discard
    if literal.len > 0:
      result = NativeDefault(kind: ndCast, typeSymbol: typeSymbol,
        children: @[NativeDefault(kind: literal_kind, value: literal)])
  of "bracket", "curly":
    let kind = if value.tagIs("bracket"): ndList else: ndSet
    result = NativeDefault(kind: kind)
    while parts.hasMore:
      let item = readDefaultExpr(parts, context, layouts)
      if item.isNil:
        return nil
      result.children.add item
      parts.skip
  of "prefix":
    if not parts.hasMore:
      return
    let operator = defaultRoutineOrigin(parts, context)
    if symbolModule(operator) == context.systemModule and symbolBase(operator) == "@":
      parts.skip
      if parts.tagIs("bracket"):
        result = readDefaultExpr(parts, context, layouts)
        if not result.isNil:
          result.value = "@"
  of "objconstr":
    if typeSymbol.len > 0 and parts.hasMore and parts.kind == Symbol:
      parts.skip
      if not parts.hasMore:
        result = NativeDefault(kind: ndConstruct, typeSymbol: typeSymbol)
  of "hstdconv", "hsubconv", "conv":
    if not parts.hasMore:
      return
    parts.skip # The source type node, usually (empty) for an implicit conversion.
    let source = readDefaultExpr(parts, context, layouts)
    if source.isNil:
      return
    if source.kind == ndList or (source.kind == ndLiteral and source.value == "nil"):
      result = source # These use the surrounding parameter's type.
    elif typeOrdinal(typeSymbol) in [ord(tyOpenArray), ord(tyVarargs)]:
      result = source # Open arrays have no explicit conversion syntax.
    elif typeSymbol.len > 0:
      result = NativeDefault(kind: ndCast, typeSymbol: typeSymbol, children: @[source])
  of "call", "command":
    if not parts.hasMore:
      return
    let symbol = defaultSymbol(parts)
    let origin = defaultRoutineOrigin(parts, context)
    let name = symbolBase(origin)
    parts.skip
    if symbolModule(origin) == context.systemModule and name in ["high", "low"] and
        parts.tagIs("ht"):
      var operand = parts.childCursor()
      operand.skip() # Type of the typedesc expression.
      if operand.hasMore and operand.kind == Symbol:
        let typeName = symbolBase(operand.symName)
        if symbolModule(operand.symName) == context.systemModule and typeName in [
          "int", "int8", "int16", "int32", "int64", "uint", "uint8", "uint16",
          "uint32", "uint64", "float", "float32", "float64", "char", "bool"
        ]:
          return NativeDefault(
            kind: ndCall, children: @[
              NativeDefault(kind: ndSystem, value: name),
              NativeDefault(kind: ndSystem, value: typeName),
            ]
          )
    let callee =
      if symbol in context.imports:
        NativeDefault(
          kind: ndImport, value: symbolBase(symbol), importModule: context.imports[symbol]
        )
      elif symbol in context.routines:
        NativeDefault(kind: ndRoutine, value: symbol)
      else:
        return
    result = NativeDefault(kind: ndCall, children: @[callee])
    while parts.hasMore:
      let arg = readDefaultExpr(parts, context, layouts)
      if arg.isNil:
        return nil
      result.children.add arg
      parts.skip
  else:
    discard

proc findSemanticDeclaration(modules: var seq[bif.BifModule], symbol: string): Cursor

proc parseNativeProc(declaration: Cursor, abi: AbiProcEntry,
    layouts: Table[string, AbiTypeEntry], modules: var seq[bif.BifModule],
    defaults: ptr NativeDefaultContext = nil): NativeProc =
  result.genericOrigin = abi.genericOrigin
  result.name = symbolBase(abi.nifSymbol)
  result.nifSymbol = abi.nifSymbol
  result.cSymbol = abi.cSymbol
  result.borrowedRoutine = abi.borrowedRoutine
  result.returnLowering = abi.returnLowering
  result.callConv = "nimcall"
  result.mayRaise = abi.mayRaise
  result.iteratorRoutine = not declaration.findChildTag("iterator").cursorIsNil
  result.discardable = declaration.isDiscardable
  let descriptor = declaration.findChildTag("td")
  let proc_type = declaration.declarationType
  if descriptor.cursorIsNil and proc_type in layouts:
    let signature = layouts[proc_type].procInfo
    if signature.unresolvedParams.len > 0:
      fail("missing parameter declarations for " & abi.nifSymbol & ": " &
        signature.unresolvedParams.join(", "))
    result.params = signature.params
    result.returnTypeSymbol = signature.returnTypeSymbol
    result.returnByVar = signature.returnByVar
    result.returnByLent = signature.returnByLent
    result.closureEnv = signature.closureEnv
    return
  if result.iteratorRoutine:
    if not descriptor.cursorIsNil:
      var part = descriptor.childCursor()
      while part.hasMore:
        if part.kind == Ident and part.strVal == "closure":
          result.closureEnv = true
        part.skip
  let formals = declaration.findDescendantTag("formalparams")
  if formals.cursorIsNil:
    fail("missing resolved signature for " & abi.nifSymbol)

  var children = formals.childCursor()
  if children.hasMore:
    children.skip # expression flags
  if children.hasMore:
    if children.kind == Symbol:
      result.returnTypeSymbol = children.symName
      result.returnByVar = typeOrdinal(result.returnTypeSymbol) == ord(tyVar)
      result.returnByLent = typeOrdinal(result.returnTypeSymbol) == ord(tyLent)
    elif children.kind == TagLit and children.tagName == "td":
      let typeId = children.findChildKind(SymbolDef)
      if not typeId.cursorIsNil:
        result.returnTypeSymbol = typeId.symName
        result.returnByVar = typeOrdinal(result.returnTypeSymbol) == ord(tyVar)
        result.returnByLent = typeOrdinal(result.returnTypeSymbol) == ord(tyLent)
    children.skip
  # The formal slots determine the signature. Effects can contain the first
  # definition of a parameter or copies of parameters from nested callbacks.
  while children.hasMore:
    let parameter =
      if children.kind == Symbol: findSemanticDeclaration(modules, children.symName)
      else: children
    if parameter.tagIs("sd") and not parameter.findChildTag("param").cursorIsNil:
      var param = parameter.parseParam
      var fields = parameter.childCursor()
      while fields.hasMore:
        if fields.kind == Symbol and fields.symName == abi.nifSymbol:
          fields.skip # The parameter's default AST follows its owner.
          readParamDefault(fields, layouts, param)
          if defaults != nil and param.defaultValue.len == 0:
            param.defaultExpr = readDefaultExpr(fields, defaults[], layouts)
          break
        fields.skip
      result.params.add param
    elif children.kind == Symbol:
      fail("missing parameter " & children.symName & " for " & abi.nifSymbol)
    children.skip

proc unwrapSignatureTypes(procInfo: var NativeProc, layouts: Table[string, AbiTypeEntry]) =
  for param in procInfo.params.mitems:
    let modifierKind = typeOrdinal(param.typeSymbol)
    if modifierKind in [ord(tyVar), ord(tySink), ord(tyOwned), ord(tyLent)]:
      if param.typeSymbol notin layouts or layouts[param.typeSymbol].elementTypeSymbol.len == 0:
        fail("native ABI parameter modifier has no payload: " & param.typeSymbol)
      param.byVar = modifierKind == ord(tyVar)
      param.bySink = modifierKind == ord(tySink)
      param.typeSymbol = layouts[param.typeSymbol].elementTypeSymbol
  if procInfo.returnByVar or procInfo.returnByLent:
    let modifier = if procInfo.returnByVar: "var" else: "lent"
    if procInfo.returnTypeSymbol notin layouts:
      fail("native ABI " & modifier & " return type has no layout: " & procInfo.returnTypeSymbol)
    let wrapper = layouts[procInfo.returnTypeSymbol]
    if wrapper.kind != modifier or wrapper.elementTypeSymbol.len == 0:
      fail("native ABI " & modifier & " return type has an invalid layout: " &
        procInfo.returnTypeSymbol)
    procInfo.returnTypeSymbol = wrapper.elementTypeSymbol

proc applyLayout(typ: var NativeType, layouts: Table[string, AbiTypeEntry]): bool =
  if typ.typeId notin layouts:
    return false
  let declared = layouts[typ.typeId]
  if typ.kind == ntAlias and declared.kind == "alias" and declared.elementTypeSymbol.len > 0:
    typ.elementTypeSymbol = declared.elementTypeSymbol
  if typ.kind == ntAlias and typ.elementTypeSymbol == typ.typeId:
    case declared.kind
    of "object":
      typ.kind = ntObject
    of "enum":
      typ.kind = ntEnum
    of "distinct":
      typ.kind = ntDistinct
    of "array":
      typ.kind = ntArray
    of "sequence":
      typ.kind = ntSequence
    of "set":
      typ.kind = ntSet
    of "tuple":
      typ.kind = ntTuple
    of "proc":
      typ.kind = ntProc
    of "pointer":
      typ.kind = ntPointer
    of "ref":
      typ.kind = ntRef
    of "uncheckedarray":
      typ.kind = ntUncheckedArray
    of "range":
      typ.kind = ntRange
    else:
      return false
  typ.size = declared.size
  typ.alignment = declared.alignment
  typ.layoutFingerprint = declared.layoutFingerprint
  typ.inheritable = declared.inheritable
  typ.packed = declared.packed
  typ.union = declared.union
  typ.enumValues = declared.enumValues
  typ.rangeLow = declared.rangeLow
  typ.rangeHigh = declared.rangeHigh

  var recordLayout = declared
  if typ.kind == ntRefObject and recordLayout.record.len == 0 and
      recordLayout.elementTypeSymbol in layouts:
    recordLayout = layouts[recordLayout.elementTypeSymbol]
  typ.baseTypeSymbol = recordLayout.baseTypeSymbol
  if typ.kind == ntArray:
    typ.indexTypeSymbol = declared.indexTypeSymbol
    typ.arrayLength = declared.arrayLength
  if typ.kind != ntAlias:
    typ.elementTypeSymbol = declared.elementTypeSymbol
  typ.varargsConverter = declared.varargsConverter
  if typ.kind == ntProc:
    typ.procInfo = declared.procInfo
  typ.record = recordLayout.record
  result = true

proc typeFromLayout(layout: AbiTypeEntry): NativeType =
  result.name =
    "NativeAbi" & layout.typeSymbol.multiReplace(("`", ""), (".", "_"), ("-", "_"))
  result.nifSymbol = layout.typeSymbol
  result.typeId = layout.typeSymbol
  result.baseTypeSymbol = layout.baseTypeSymbol
  result.indexTypeSymbol = layout.indexTypeSymbol
  result.elementTypeSymbol = layout.elementTypeSymbol
  result.varargsConverter = layout.varargsConverter
  result.arrayLength = layout.arrayLength
  result.rangeLow = layout.rangeLow
  result.rangeHigh = layout.rangeHigh
  result.size = layout.size
  result.alignment = layout.alignment
  result.layoutFingerprint = layout.layoutFingerprint
  result.inheritable = layout.inheritable
  result.packed = layout.packed
  result.union = layout.union
  result.enumValues = layout.enumValues
  result.record = layout.record
  result.procInfo = layout.procInfo
  case layout.kind
  of "alias":
    result.kind = ntAlias
  of "object":
    result.kind = ntObject
  of "enum":
    result.kind = ntEnum
  of "distinct":
    result.kind = ntDistinct
  of "array":
    result.kind = ntArray
  of "sequence":
    result.kind = ntSequence
  of "set":
    result.kind = ntSet
  of "tuple":
    result.kind = ntTuple
  of "openarray":
    result.kind = ntOpenArray
  of "varargs":
    result.kind = ntVarargs
  of "proc":
    result.kind = ntProc
  of "range":
    result.kind = ntRange
  of "pointer":
    result.kind = ntPointer
  of "ref":
    result.kind = ntRef
  of "uncheckedarray":
    result.kind = ntUncheckedArray
  else:
    fail("unsupported native ABI layout kind: " & layout.kind)

func stdContainerArity(module, name: string): int =
  case module
  of "std/tables":
    case name
    of "Table", "OrderedTable", "TableRef", "OrderedTableRef": 2
    of "CountTable", "CountTableRef": 1
    else: 0
  of "std/sets":
    if name in ["HashSet", "OrderedSet"]: 1 else: 0
  of "std/deques":
    if name == "Deque": 1 else: 0
  of "std/options":
    if name == "Option": 1 else: 0
  of "system":
    case name
    of "HSlice": 2
    of "Slice": 1
    else: 0
  else: 0

proc initStdContainer(
    module, sourceName: string,
    layout: AbiTypeEntry,
    sourceArguments: seq[string],
    typ: var NativeType,
): bool =
  var name = sourceName
  var arguments = sourceArguments
  if module == "system" and name == "Slice" and arguments.len == 1:
    name = "HSlice"
    arguments.add arguments[0]
  let arity = stdContainerArity(module, name)
  let layoutKind = if name in ["TableRef", "OrderedTableRef", "CountTableRef"]: "ref"
                   else: "object"
  if layout.kind != layoutKind or arity == 0 or arguments.len != arity:
    return false
  typ = NativeType(
    name: name,
    nifSymbol: layout.typeSymbol,
    typeId: layout.typeSymbol,
    kind: ntImportedGeneric,
    size: layout.size,
    alignment: layout.alignment,
    layoutFingerprint: layout.layoutFingerprint,
    importModule: (if module == "system": "" else: module),
    genericArguments: arguments,
  )
  result = true

proc parseStdContainer(
    node: Cursor,
    stdContainerModules: Table[string, string],
    layouts: Table[string, AbiTypeEntry],
    typ: var NativeType,
): bool =
  if node.kind != TagLit or node.tagName != "at":
    return false

  var symbols: seq[string]
  var arguments: seq[string]
  var children = node.childCursor()
  while children.hasMore:
    case children.kind
    of Symbol:
      symbols.add children.symName
    of TagLit:
      if children.tagName == "td" and symbols.len == 0:
        let instance = children.findChildKind(SymbolDef)
        if instance.cursorIsNil:
          return false
        symbols.add instance.symName
      elif children.tagName in ["ht", "tuplety"]:
        let typeDesc = children.findChildTag("td")
        if children.tagName == "tuplety" and typeDesc.cursorIsNil:
          return false
        let argument =
          if children.tagName == "tuplety":
            typeDesc.lastCompilerTypeSon
          else:
            let symbol = children.findLastChildKind(Symbol)
            if symbol.cursorIsNil: "" else: symbol.symName
        if argument.len == 0:
          return false
        arguments.add argument
      else:
        return false
    of DotToken:
      discard
    else:
      return false
    children.skip

  if symbols.len != 2 or symbolModule(symbols[1]) notin stdContainerModules or
      symbols[0] notin layouts:
    return false
  let module = stdContainerModules[symbolModule(symbols[1])]
  result = initStdContainer(
    module, symbolBase(symbols[1]), layouts[symbols[0]], arguments, typ
  )

proc collectStdContainers(
    node: Cursor,
    stdContainerModules: Table[string, string],
    layouts: Table[string, AbiTypeEntry],
    instances: var Table[string, NativeType],
    skipTypes: var Table[string, bool],
) =
  if node.kind != TagLit:
    return
  var typ: NativeType
  if parseStdContainer(node, stdContainerModules, layouts, typ):
    instances[typ.typeId] = typ
    skipTypes[typ.nifSymbol] = true
    skipTypes[typ.typeId] = true
  var children = node.childCursor()
  while children.hasMore:
    if children.kind == TagLit:
      collectStdContainers(children, stdContainerModules, layouts, instances, skipTypes)
    children.skip

func isMaterializedKind(kind: string): bool =
  kind in
    ["alias", "object", "enum", "distinct", "array", "sequence", "set", "tuple", "openarray", "varargs",
     "proc", "range", "pointer", "ref", "uncheckedarray"]

proc addLayoutDependency(
  layoutSymbol: string,
  layouts: Table[string, AbiTypeEntry],
  dependencies: var Table[string, bool],
)

proc collectLayoutDependencies(
  layout: AbiTypeEntry,
  layouts: Table[string, AbiTypeEntry],
  dependencies: var Table[string, bool],
)

proc collectRecordDependencies(
  record: seq[NativeRecordPart],
  layouts: Table[string, AbiTypeEntry],
  dependencies: var Table[string, bool],
)

proc collectBranchDependencies(
    branches: seq[NativeBranch],
    layouts: Table[string, AbiTypeEntry],
    dependencies: var Table[string, bool],
) =
  for branch in branches:
    collectRecordDependencies(branch.record, layouts, dependencies)

proc collectRecordDependencies(
    record: seq[NativeRecordPart],
    layouts: Table[string, AbiTypeEntry],
    dependencies: var Table[string, bool],
) =
  for part in record:
    case part.kind
    of nrField:
      addLayoutDependency(part.field.typeSymbol, layouts, dependencies)
    of nrCase:
      addLayoutDependency(part.discriminant.typeSymbol, layouts, dependencies)
      collectBranchDependencies(part.branches, layouts, dependencies)

proc collectLayoutDependencies(
    layout: AbiTypeEntry,
    layouts: Table[string, AbiTypeEntry],
    dependencies: var Table[string, bool],
) =
  if layout.typeSymbol.len == 0 or layout.typeSymbol in dependencies:
    return
  dependencies[layout.typeSymbol] = true
  addLayoutDependency(layout.baseTypeSymbol, layouts, dependencies)
  addLayoutDependency(layout.indexTypeSymbol, layouts, dependencies)
  addLayoutDependency(layout.elementTypeSymbol, layouts, dependencies)
  addLayoutDependency(layout.procInfo.returnTypeSymbol, layouts, dependencies)
  for param in layout.procInfo.params:
    addLayoutDependency(param.typeSymbol, layouts, dependencies)
  collectRecordDependencies(layout.record, layouts, dependencies)

proc addLayoutDependency(
    layoutSymbol: string,
    layouts: Table[string, AbiTypeEntry],
    dependencies: var Table[string, bool],
) =
  if layoutSymbol.len == 0 or layoutSymbol in dependencies or layoutSymbol notin layouts:
    return
  collectLayoutDependencies(layouts[layoutSymbol], layouts, dependencies)

proc collectReferencedBranchDependencies(
  branches: seq[NativeBranch],
  layouts: Table[string, AbiTypeEntry],
  requiredTypes: var Table[string, bool],
  skipInternal: Table[string, bool],
  opaqueTypes: Table[string, bool],
)

proc collectReferencedRecordDependencies(
  record: seq[NativeRecordPart],
  layouts: Table[string, AbiTypeEntry],
  requiredTypes: var Table[string, bool],
  skipInternal: Table[string, bool],
  opaqueTypes: Table[string, bool],
)

proc collectReferencedLayoutDependencies(
  layout: AbiTypeEntry,
  layouts: Table[string, AbiTypeEntry],
  requiredTypes: var Table[string, bool],
  skipInternal: Table[string, bool],
  opaqueTypes: Table[string, bool],
)

proc shouldSkipReferencedType(
    symbol: string, layouts: Table[string, AbiTypeEntry]
): bool =
  if symbol.len == 0 or symbol notin layouts:
    return false
  let layout = layouts[symbol]
  let usableUnknownLayout =
    layout.kind in ["alias", "openarray", "varargs", "sequence", "set", "uncheckedarray"] or
    layout.kind in ["distinct", "pointer", "ref"] and layout.elementTypeSymbol.len > 0 or
    layout.kind == "range" and layout.rangeLow.len > 0 and layout.rangeHigh.len > 0 or
    layout.kind == "proc" and layout.procInfo.nifSymbol.len > 0 or
    layout.kind == "array" and (
      layout.arrayLength >= 0 or
      layout.indexTypeSymbol.len > 0 and layout.elementTypeSymbol.len > 0
    ) or layout.kind in ["object", "tuple"] and layout.record.len > 0
  layout.size < 0 and not usableUnknownLayout or
    layout.kind in ["genericbody", "genericinvocation"]

proc collectReferencedType(
    symbol: string,
    layouts: Table[string, AbiTypeEntry],
    requiredTypes: var Table[string, bool],
    skipInternal: Table[string, bool],
    opaqueTypes: Table[string, bool],
) =
  if symbol.len == 0 or symbol in skipInternal:
    return
  if symbol in requiredTypes:
    return
  if symbol in opaqueTypes:
    requiredTypes[symbol] = true
    return
  if symbol notin layouts:
    requiredTypes[symbol] = true
    return
  if shouldSkipReferencedType(symbol, layouts):
    return
  requiredTypes[symbol] = true
  collectReferencedLayoutDependencies(
    layouts[symbol], layouts, requiredTypes, skipInternal, opaqueTypes
  )

proc collectReferencedBranchDependencies(
    branches: seq[NativeBranch],
    layouts: Table[string, AbiTypeEntry],
    requiredTypes: var Table[string, bool],
    skipInternal: Table[string, bool],
    opaqueTypes: Table[string, bool],
) =
  for branch in branches:
    collectReferencedRecordDependencies(
      branch.record, layouts, requiredTypes, skipInternal, opaqueTypes
    )

proc collectReferencedRecordDependencies(
    record: seq[NativeRecordPart],
    layouts: Table[string, AbiTypeEntry],
    requiredTypes: var Table[string, bool],
    skipInternal: Table[string, bool],
    opaqueTypes: Table[string, bool],
) =
  for part in record:
    case part.kind
    of nrField:
      collectReferencedType(
        part.field.typeSymbol, layouts, requiredTypes, skipInternal, opaqueTypes
      )
    of nrCase:
      collectReferencedType(
        part.discriminant.typeSymbol, layouts, requiredTypes, skipInternal, opaqueTypes
      )
      collectReferencedBranchDependencies(
        part.branches, layouts, requiredTypes, skipInternal, opaqueTypes
      )

proc collectReferencedLayoutDependencies(
    layout: AbiTypeEntry,
    layouts: Table[string, AbiTypeEntry],
    requiredTypes: var Table[string, bool],
    skipInternal: Table[string, bool],
    opaqueTypes: Table[string, bool],
) =
  collectReferencedType(
    layout.baseTypeSymbol, layouts, requiredTypes, skipInternal, opaqueTypes
  )
  collectReferencedType(
    layout.indexTypeSymbol, layouts, requiredTypes, skipInternal, opaqueTypes
  )
  collectReferencedType(
    layout.elementTypeSymbol, layouts, requiredTypes, skipInternal, opaqueTypes
  )
  collectReferencedType(
    layout.procInfo.returnTypeSymbol, layouts, requiredTypes, skipInternal, opaqueTypes
  )
  for param in layout.procInfo.params:
    collectReferencedType(
      param.typeSymbol, layouts, requiredTypes, skipInternal, opaqueTypes
    )
  collectReferencedRecordDependencies(
    layout.record, layouts, requiredTypes, skipInternal, opaqueTypes
  )

proc collectReferencedApiDependencies(
    types: seq[NativeType], layouts: Table[string, AbiTypeEntry],
    requiredTypes: var Table[string, bool],
    skipInternal, opaqueTypes: Table[string, bool],
) =
  var previous_count = -1
  while previous_count != requiredTypes.len:
    previous_count = requiredTypes.len
    for typ in types:
      if typ.kind == ntImportedGeneric and typ.typeId in requiredTypes:
        for argument in typ.genericArguments:
          collectReferencedType(argument, layouts, requiredTypes, skipInternal, opaqueTypes)
      elif typ.kind == ntAlias and not typ.imported and
          (typ.typeId in requiredTypes or typ.nifSymbol in requiredTypes):
        # Source aliases can reach types hidden by their compiler layout.
        collectReferencedType(
          typ.elementTypeSymbol, layouts, requiredTypes, skipInternal, opaqueTypes
        )

proc resolvedSemanticTypeSymbol(
    symbol: string,
    semanticTypeSymbols: Table[string, string],
    layouts: Table[string, AbiTypeEntry],
): string =
  if symbol in semanticTypeSymbols:
    return semanticTypeSymbols[symbol]
  let typeName = symbolBase(symbol)
  let moduleId = symbolModule(symbol)
  for layout in layouts.values:
    if layout.kind == typeName and symbolModule(layout.typeSymbol) == moduleId:
      return layout.typeSymbol
  symbol

proc collectPreferredLayoutNames(
    aliases: openArray[PreferredTypeAlias],
    semanticTypeSymbols: Table[string, string],
    layouts: Table[string, AbiTypeEntry],
    requiredTypes: Table[string, bool],
): Table[string, string] =
  var ambiguous: Table[string, bool]
  for alias in aliases:
    if alias.layoutSymbol in requiredTypes and alias.layoutSymbol in layouts and
        alias.layoutSymbol notin ambiguous:
      if alias.layoutSymbol notin result:
        result[alias.layoutSymbol] = alias.name
      elif result[alias.layoutSymbol] != alias.name:
        result.del alias.layoutSymbol
        ambiguous[alias.layoutSymbol] = true
  for alias in aliases:
    if alias.kind.len > 0:
      let elementSymbol =
        resolvedSemanticTypeSymbol(alias.elementSymbol, semanticTypeSymbols, layouts)
      for layout in layouts.values:
        if layout.typeSymbol in requiredTypes and layout.kind == alias.kind and
            layout.elementTypeSymbol == elementSymbol and
            layout.typeSymbol notin ambiguous:
          if layout.typeSymbol notin result:
            result[layout.typeSymbol] = alias.name
          elif result[layout.typeSymbol] != alias.name:
            result.del layout.typeSymbol
            ambiguous[layout.typeSymbol] = true

proc addAbiModule(
    modules: var seq[bif.BifModule], seenPaths: var Table[string, bool], path: string
) =
  let normalized = normalizedPath(absolutePath(path))
  if normalized notin seenPaths:
    if not fileExists(normalized):
      fail("semantic BIF not found: " & normalized)
    seenPaths[normalized] = true
    modules.add loadNativeBif(normalized)

proc loadBifModules(
    bifPath: string, description: BifNativeDescription
): seq[bif.BifModule] =
  var seenPaths: Table[string, bool]
  addAbiModule(result, seenPaths, bifPath)
  for module in description.modules:
    addAbiModule(result, seenPaths, module.bifPath)

proc findSemanticDeclaration(modules: var seq[bif.BifModule], symbol: string): Cursor =
  for module in modules.mitems:
    # A forward declaration also gets a position-only "sig" entry in the BIF
    # index. The "sd" entry carries the implementation and resolved signature.
    let declaration = bif.findDeclaration(module, symbol, "sd")
    if not declaration.cursorIsNil:
      return declaration

proc readSharedProcDefaults(routine: var NativeProc, modules: var seq[bif.BifModule],
    defaults: NativeDefaultContext, layouts: Table[string, AbiTypeEntry]) =
  for param in routine.params.mitems:
    let declaration = findSemanticDeclaration(modules, param.nifSymbol)
    if not declaration.cursorIsNil:
      var fields = declaration.childCursor()
      while fields.hasMore:
        if fields.kind == Symbol and fields.symName == routine.nifSymbol:
          fields.skip
          readParamDefault(fields, layouts, param)
          if param.defaultValue.len == 0:
            param.defaultExpr = readDefaultExpr(fields, defaults, layouts)
          break
        fields.skip

proc readModuleSource*(path: string): string

func isStdTablesSource(path: string): bool =
  let normalized = normalizedPath(path).replace('\\', '/')
  normalized.endsWith("/lib/pure/collections/tables.nim") or
    normalized.endsWith("/lib/std/tables.nim")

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

func bifIdentity(path: string): string =
  const suffix = ".s.bif"
  let name = path.extractFilename
  if name.endsWith(suffix):
    result = name[0 ..< name.len - suffix.len]

proc bifNativeDescription(
    nimcacheDir, sourceRoot, libraryName, initSymbol: string,
    routines: openArray[NativeExportSymbol],
    hooks: openArray[NativeHookSymbol],
): BifNativeDescription =
  result.libraryName = libraryName
  result.initSymbol = initSymbol

  let root = sourceRoot.normalizedAbsolutePath
  var paths: seq[string]
  for path in semanticBifPaths(nimcacheDir):
    paths.add path
  paths.sort()

  var layouts: Table[string, AbiTypeEntry]
  for path in paths:
    let source = readModuleSource(path)
    if source.len == 0:
      continue
    let identity = path.bifIdentity
    result.modules.add BifModule(identity: identity, name: source.splitFile.name,
      sourcePath: source.normalizedAbsolutePath, bifPath: path)
    if source.normalizedAbsolutePath.pathIsWithin(root):
      result.applicationModules.add identity

    var module = loadNativeBif(path)
    var parameters: Table[string, Cursor]
    for symbol, _, declaration in module.declarations:
      if declaration.tagIs("sd") and not declaration.findChildTag("param").cursorIsNil:
        parameters[symbol] = declaration
    for _, _, declaration in module.declarations:
      collectBifLayouts(declaration, layouts, addr parameters)

  finalizeLayouts(layouts)
  for layout in layouts.values:
    result.types.add layout
  result.types.sort(
    proc(left, right: AbiTypeEntry): int =
      cmp(left.typeSymbol, right.typeSymbol)
  )

  for symbol in routines:
    result.procs.add AbiProcEntry(
      borrowedRoutine: symbol.borrowedRoutine,
      genericOrigin: symbol.genericOrigin,
      nifSymbol: symbol.nifSymbol,
      cSymbol: symbol.cSymbol,
      mayRaise: symbol.mayRaise,
    )
  for hook in hooks:
    result.hooks.add AbiHookEntry(
      typeSymbol: hook.typeSymbol,
      kind: hook.hookKind,
      nifSymbol: hook.nifSymbol,
      cSymbol: hook.cSymbol,
      status: if hook.forbidden: nhForbidden else: nhCustom,
    )

proc applyTypeImport(
    typ: var NativeType, typeImport: NativeTypeImport, layouts: Table[string, AbiTypeEntry]
) =
  if typ.importModule.len > 0 and typ.importModule != typeImport.module:
    fail(
      "native type import " & typeImport.name & " conflicts with module " &
        typ.importModule
    )
  typ.importModule = typeImport.module
  typ.imported = true
  typ.sharedRootRef = typeImport.subclassable
  typ.standIn = typeImport.standIn
  typ.exported = typeImport.exported

  var equivalents: Table[string, bool]
  let imported_kind = layouts.getOrDefault(typ.typeId).kind
  equivalents[typ.typeId] = true
  for symbol in typ.equivalentTypeSymbols:
    equivalents[symbol] = true
  for layout in layouts.values:
    if layout.semanticTypeSymbol == typ.nifSymbol and
        layout.kind == imported_kind:
      equivalents[layout.typeSymbol] = true

  # Generic aliases can receive new type IDs in importing modules. The
  # compiler's nominal symbol and realized body identify them, not their
  # spelling or a coincidentally matching object layout.
  var changed = true
  while changed:
    changed = false
    for layout in layouts.values:
      let target = if layout.kind == "alias": layout.elementTypeSymbol
                   else: layout.instantiatedTypeSymbol
      if target.len == 0:
        continue
      if layout.typeSymbol in equivalents and
          target notin equivalents:
        equivalents[target] = true
        changed = true
      elif target in equivalents and
          layout.typeSymbol notin equivalents:
        equivalents[layout.typeSymbol] = true
        changed = true
  var symbols: seq[string]
  for symbol in equivalents.keys:
    if symbol != typ.typeId:
      symbols.add symbol
  symbols.sort()
  typ.equivalentTypeSymbols = symbols

proc applyTypeImports(
    api: var NativeApi, typeImports: openArray[NativeTypeImport],
    layouts: Table[string, AbiTypeEntry],
    modules: openArray[BifModule], nimcacheDir, sourceRoot: string,
    unmaterializedTypes: var seq[NativeType],
) =
  var moduleSources: Table[string, string]
  let compilerPaths = nativeCompilerSearchPaths(nimcacheDir)
  for module in modules:
    moduleSources[module.identity] = module.sourcePath
  proc matchingType(types: openArray[NativeType], selector: NativeProcSelector): int =
    result = -1
    for index, typ in types:
      if typ.name != selector.name or not selector.matchesNativeSource(
          moduleSources.getOrDefault(symbolModule(typ.nifSymbol)), sourceRoot,
          compilerPaths, typ.name):
        continue
      if result >= 0:
        fail("native type import " & selector.name &
          " matches more than one ABI type; specify its producer source")
      result = index

  for typeImport in typeImports:
    let selector = includeProc(typeImport.name, typeImport.source)
    if typeImport.name == "*":
      for typ in api.types.mitems:
        if not typ.privateContractType and typ.kind != ntImportedGeneric and
            selector.matchesNativeSource(
              moduleSources.getOrDefault(symbolModule(typ.nifSymbol)), sourceRoot,
              compilerPaths, typ.name):
          typ.applyTypeImport(typeImport, layouts)
      for typ in unmaterializedTypes.mitems:
        if not typ.privateContractType and selector.matchesNativeSource(
            moduleSources.getOrDefault(symbolModule(typ.nifSymbol)), sourceRoot,
            compilerPaths, typ.name):
          typ.applyTypeImport(typeImport, layouts)
      continue
    var typeImport = typeImport
    let abiIndex = matchingType(api.types, selector)
    if abiIndex >= 0:
      let source = moduleSources.getOrDefault(symbolModule(api.types[abiIndex].nifSymbol))
      if typeImport.standIn:
        typeImport.module = standInModulePlaceholder(source)
      api.types[abiIndex].applyTypeImport(typeImport, layouts)
      api.types[abiIndex].declaringSource = source
      continue
    # A projected declaration may use a public type with no emitted C layout.
    # Import the original Nim declaration even when no native routine uses it.
    let sourceIndex = if typeImport.subclassable: -1 else: matchingType(unmaterializedTypes, selector)
    # An inferred descendant that nothing compiled has no layout to share.
    if sourceIndex < 0 and typeImport.inferred:
      continue
    if sourceIndex < 0:
      fail("native type import " & typeImport.name &
        " was not found in the generated native ABI")
    var typ = unmaterializedTypes[sourceIndex]
    unmaterializedTypes.delete sourceIndex
    typ.applyTypeImport(typeImport, layouts)
    typ.declaringSource = moduleSources.getOrDefault(symbolModule(typ.nifSymbol))
    api.types.add typ

proc configuredGenericImports(
    imports: openArray[NativeTypeImport],
    heads: Table[string, string],
    concrete: openArray[NativeType],
    modules: openArray[BifModule],
    nimcacheDir, sourceRoot: string,
    layouts: Table[string, AbiTypeEntry],
    instances: var Table[string, NativeType],
): seq[NativeTypeImport] =
  # Generic declarations have no concrete layout. Match the configured source
  # against their nominal BIF symbol, then import each realized argument list.
  if imports.len == 0:
    return
  var sources: Table[string, string]
  for module in modules:
    sources[module.identity] = module.sourcePath
  let paths = nativeCompilerSearchPaths(nimcacheDir)
  var realizedHeads: HashSet[string]
  for layout in layouts.values:
    realizedHeads.incl layout.genericTypeSymbol
  var imports_by_head: Table[string, NativeTypeImport]
  for item in imports:
    var matched = ""
    for type_id, symbol in heads:
      let name = symbolBase(symbol)
      if (item.name == "*" and type_id in realizedHeads or name == item.name) and
          includeProc(item.name, item.source).matchesNativeSource(
            sources[symbolModule(symbol)], sourceRoot, paths, name
          ):
        if item.name != "*" and matched.len > 0 and matched != symbol:
          fail("native type import " & item.name &
            " matches more than one ABI type; specify its producer source")
        matched = symbol
        var concreteImport = item
        concreteImport.name = name
        imports_by_head[type_id] = concreteImport
    if matched.len == 0 or item.name == "*":
      result.add item
    else:
      for typ in concrete:
        if typ.name == item.name and
            includeProc(item.name, item.source).matchesNativeSource(
              sources.getOrDefault(symbolModule(typ.nifSymbol)), sourceRoot, paths, item.name
            ):
          fail("native type import " & item.name &
            " matches more than one ABI type; specify its producer source")

  var materialized: Table[string, bool]
  for layout in layouts.values:
    if layout.genericTypeSymbol in imports_by_head:
      let item = imports_by_head[layout.genericTypeSymbol]
      materialized[heads[layout.genericTypeSymbol]] = true
      instances[layout.typeSymbol] = NativeType(
        name: item.name, nifSymbol: layout.typeSymbol, typeId: layout.typeSymbol,
        kind: ntImportedGeneric, size: layout.size, alignment: layout.alignment,
        imported: true, exported: item.exported, importModule: item.module,
        genericOrigin: heads[layout.genericTypeSymbol],
        genericArguments: layout.genericArguments,
      )
  for type_id, item in imports_by_head:
    if heads[type_id] notin materialized:
      fail("native type import " & item.name & " has no realized generic instance")

proc importedTypeSymbols(
    api: NativeApi, layouts: Table[string, AbiTypeEntry]
): Table[string, bool] =
  for typ in api.types:
    if not typ.imported:
      continue
    if typ.nifSymbol.len > 0:
      result[typ.nifSymbol] = true
    if typ.typeId.len > 0:
      result[typ.typeId] = true
    for symbol in typ.equivalentTypeSymbols:
      if symbol.len > 0:
        result[symbol] = true

  for layout in layouts.values:
    if layout.kind == "ref" and layout.elementTypeSymbol in result:
      result[layout.typeSymbol] = true

proc collectImportedDefaultTypes(
    expression: NativeDefault, imported: Table[string, bool],
    required: var Table[string, bool],
) =
  if expression.isNil:
    return
  if expression.typeSymbol in imported:
    required[expression.typeSymbol] = true
  for child in expression.children:
    collectImportedDefaultTypes(child, imported, required)

func objectPayload(
    symbol: string, layouts: Table[string, AbiTypeEntry], requireRef = false
): string =
  var current = symbol
  var seen: seq[string]
  var dereferenced = false
  while current in layouts and current notin seen:
    seen.add current
    let layout = layouts[current]
    case layout.kind
    of "object":
      if dereferenced or not requireRef:
        return current
      return ""
    of "ref":
      if dereferenced: return ""
      dereferenced = true
    of "alias": discard
    else: return ""
    current = layout.elementTypeSymbol

iterator objectAncestors(payload: string, layouts: Table[string, AbiTypeEntry]): string =
  var current = payload
  var seen: seq[string]
  while current.len > 0 and current notin seen:
    seen.add current
    current = objectPayload(layouts[current].baseTypeSymbol, layouts)
    if current.len > 0: yield current

proc buildNativeApi(
    nimcacheDir, bifPath: string,
    sourceDescription: BifNativeDescription,
    typeImports: openArray[NativeTypeImport],
    opaqueExports: openArray[NativeOpaqueExport],
    unusedInferredTypes: HashSet[string],
    sourceRoot: string,
    defaultImports: openArray[NativeDefaultImport],
    projections: openArray[PublicNativeProjection],
): NativeApi =
  var description = sourceDescription
  result.libraryName = description.libraryName
  result.initSymbol = description.initSymbol

  var module_sources: Table[string, string]
  for module in description.modules:
    module_sources[module.identity] = module.sourcePath

  var layouts: Table[string, AbiTypeEntry]
  var preferredTypeIndexes: Table[string, int]
  for layout in description.types:
    layouts[layout.typeSymbol] = layout

  var modules = loadBifModules(bifPath, description)
  for item in description.procs.mitems:
    let declaration = findSemanticDeclaration(modules, item.nifSymbol)
    if declaration.cursorIsNil:
      fail("semantic declaration not found for " & item.nifSymbol)
    var semantic = parseNativeProc(declaration, item, layouts, modules)
    let descriptor = declaration.findChildTag("td")
    if not descriptor.cursorIsNil:
      let proc_type = descriptor.findChildKind(SymbolDef).symName
      if proc_type in layouts and layouts[proc_type].kind == "proc":
        # Generic instances can retain the declaration's source return node.
        # The compiler's concrete proc type carries the actual result type.
        semantic.returnTypeSymbol = layouts[proc_type].procInfo.returnTypeSymbol
        semantic.returnByVar = typeOrdinal(semantic.returnTypeSymbol) == ord(tyVar)
        semantic.returnByLent = typeOrdinal(semantic.returnTypeSymbol) == ord(tyLent)
    item.resolvedReturnTypeSymbol = semantic.returnTypeSymbol
    unwrapSignatureTypes(semantic, layouts)
    item.returnTypeSymbol = semantic.returnTypeSymbol
    item.params = semantic.params
    item.returnLowering = if semantic.returnTypeSymbol.len == 0: nlVoid else: nlDirect
    for param in item.params.mitems:
      if param.typeSymbol in layouts and layouts[param.typeSymbol].kind in ["openarray", "varargs"]:
        param.lowering = nlPointer
        param.hiddenLengthCount = 1
      elif param.byVar:
        param.lowering = nlPointer
      else:
        param.lowering = nlDirect
  var skipSystemModuleTypeSymbols: Table[string, bool]
  var stdContainerModules: Table[string, string]
  var signatureTypeSymbols, contractTypeSymbols: Table[string, bool]
  # Projected client declarations can use types absent from native routines.
  # Retain their compiler identities and follow the same ABI layout closure.
  for projection in projections:
    for symbol in projection.declaration.typeSymbols:
      signatureTypeSymbols[symbol] = true
      contractTypeSymbols[symbol] = true
  for item in description.procs:
    if item.returnTypeSymbol.len > 0:
      signatureTypeSymbols[item.returnTypeSymbol] = true
    for param in item.params:
      signatureTypeSymbols[param.typeSymbol] = true
  var defaults: NativeDefaultContext
  for module in description.modules:
    if module.name == "system":
      skipSystemModuleTypeSymbols[module.identity] = true
      stdContainerModules[module.identity] = "system"
      if module.sourcePath.replace('\\', '/').endsWith("/lib/system.nim"):
        defaults.systemModule = module.identity
    if module.name == "tables":
      if module.sourcePath.isStdTablesSource:
        stdContainerModules[module.identity] = "std/tables"
    if module.name == "options":
      if module.sourcePath.replace('\\', '/').endsWith("/lib/pure/options.nim"):
        stdContainerModules[module.identity] = "std/options"
    if module.name in ["sets", "deques"]:
      let source = module.sourcePath.replace('\\', '/')
      if source.endsWith("/lib/pure/collections/" & module.name & ".nim") or
          source.endsWith("/lib/std/" & module.name & ".nim"):
        stdContainerModules[module.identity] = "std/" & module.name

  var importedGenericTypes: Table[string, NativeType]
  var std_container_symbols, generic_heads: Table[string, string]
  var skipStdContainerTypes: Table[string, bool]
  var unmaterializedTypes: seq[NativeType]
  var preferredTypeAliases: seq[PreferredTypeAlias]
  var applicationModules: Table[string, bool]
  var seenSemanticTypes: Table[string, bool]
  for identity in description.applicationModules:
    applicationModules[identity] = true
  for moduleIndex, module in modules.mpairs:
    for nifSymbol, visibility, declaration in module.declarations:
      let moduleId = symbolModule(nifSymbol)
      if moduleId != defaults.systemModule and declaration.tagIs("sd") and
          (nifSymbol.startsWith("high.") or nifSymbol.startsWith("low.") or
           nifSymbol.startsWith("@.")):
        let origin = declaration.instantiatedFrom()
        if symbolModule(origin) == defaults.systemModule:
          defaults.systemInstances[nifSymbol] = origin
      let inspectDeclaration = visibility == ivExported or nifSymbol in contractTypeSymbols
      if not declaration.findChildTag("enumfield").cursorIsNil:
        let enumType = declaration.findChildKind(Symbol)
        if not enumType.cursorIsNil:
          defaults.enums[nifSymbol] = enumType.symName
      if inspectDeclaration:
        if not declaration.findChildTag("type").cursorIsNil and
            not declaration.findChildTag("type0").cursorIsNil:
          let is_generic =
            not declaration.findChildTag("type0").findChildTag("genericparams").cursorIsNil
          if moduleId in stdContainerModules or is_generic:
            let type_desc = declaration.findChildTag("td")
            if not type_desc.cursorIsNil:
              let type_id = type_desc.findChildKind(SymbolDef)
              if not type_id.cursorIsNil:
                if moduleId in stdContainerModules:
                  std_container_symbols[type_id.symName] = nifSymbol
                if is_generic and visibility == ivExported:
                  generic_heads[type_id.symName] = nifSymbol
          collectStdContainers(
            declaration, stdContainerModules, layouts, importedGenericTypes,
            skipStdContainerTypes,
          )
          var typ: NativeType
          if parseNativeType(declaration, nifSymbol, typ):
            typ.declaringSource = module_sources.getOrDefault(moduleId)
            typ.privateContractType = visibility != ivExported
            let typeKey = typ.nifSymbol & "\x1f" & typ.typeId
            if typeKey in seenSemanticTypes:
              continue
            seenSemanticTypes[typeKey] = true
            let hasLayout = applyLayout(typ, layouts)
            if stdContainerModules.getOrDefault(moduleId) == "system" and
                typ.name == "BackwardsIndex" and typ.kind == ntDistinct:
              typ.imported = true
            if typ.kind != ntAlias and not hasLayout:
              typ.size = -1
              typ.alignment = -1
              unmaterializedTypes.add typ
              continue
            if stdContainerArity(
              stdContainerModules.getOrDefault(symbolModule(typ.nifSymbol)),
              symbolBase(typ.nifSymbol),
            ) > 0:
              continue
            if typ.nifSymbol in skipStdContainerTypes or
                typ.typeId in skipStdContainerTypes:
              continue
            result.types.add typ
            # Only root aliases should name equivalent layouts from dependencies.
            if moduleIndex == 0 and visibility == ivExported:
              let alias = parsePreferredTypeAlias(declaration, nifSymbol)
              if alias.name.len > 0:
                preferredTypeAliases.add alias
                preferredTypeIndexes[alias.name] = result.types.high

  # Signatures carry compiler type references rather than source generic
  # expressions, so retain the generic head and arguments from their layouts.
  for layout in layouts.values:
    if layout.genericTypeSymbol in std_container_symbols:
      let symbol = std_container_symbols[layout.genericTypeSymbol]
      var typ: NativeType
      if initStdContainer(
        stdContainerModules[symbolModule(symbol)], symbolBase(symbol), layout,
        layout.genericArguments, typ,
      ):
        importedGenericTypes[typ.typeId] = typ

  let ordinary_imports = configuredGenericImports(
    typeImports, generic_heads, result.types, description.modules, nimcacheDir, sourceRoot,
    layouts, importedGenericTypes,
  )
  for typ in importedGenericTypes.values:
    result.types.add typ

  result.applyTypeImports(
    ordinary_imports, layouts, description.modules, nimcacheDir, sourceRoot, unmaterializedTypes
  )
  # Name each stand-in's base by its imported declaration, even when the
  # source inherits through an alias with its own compiler type ID.
  var importedPayloads: Table[string, string]
  for typ in result.types:
    if typ.imported:
      let payload = objectPayload(typ.typeId, layouts)
      if payload.len > 0: importedPayloads[payload] = typ.typeId
  for typ in result.types.mitems:
    if typ.standIn and typ.baseTypeSymbol in layouts:
      let payload = objectPayload(typ.baseTypeSymbol, layouts)
      if payload in importedPayloads:
        typ.baseTypeSymbol = importedPayloads[payload]
      var base = layouts[typ.baseTypeSymbol]
      if base.kind == "ref" and base.elementTypeSymbol in layouts:
        base = layouts[base.elementTypeSymbol]
      typ.baseSemanticSymbol = base.semanticTypeSymbol
  # A named ptr object is a handle, not a declaration of its anonymous
  # payload. Prefer the original nominal type when consumers can import it.
  let pointer_import_paths = nativeCompilerSearchPaths(nimcacheDir)
  for typ in result.types.mitems:
    if not typ.anonymousObjectPointer or typ.imported or typ.privateContractType or
        typ.declaringSource.pathIsWithin(sourceRoot) or
        result.types.anyIt(it.standIn and it.declaringSource == typ.declaringSource):
      continue
    var import_path = ""
    var longest_root = 0
    for root in pointer_import_paths:
      if root.len > longest_root and typ.declaringSource.pathIsWithin(root):
        import_path = relativePath(typ.declaringSource, root).replace('\\', '/')
        import_path = import_path.changeFileExt("")
        longest_root = root.len
    if import_path.len > 0:
      typ.applyTypeImport(importType(typ.name, import_path, exported = false), layouts)

  var opaqueTypes = importedTypeSymbols(result, layouts)
  for typ in result.types:
    if typ.anonymousObjectPointer:
      opaqueTypes[typ.typeId] = true

  var selectedOpaqueTypes: Table[string, string]
  var hiddenOpaqueDependencies: Table[string, bool]
  var pointerSize = -1'i64
  var pointerAlignment = -1'i64
  for layout in layouts.values:
    if typeOrdinal(layout.typeSymbol) == ord(tyPointer) and layout.size >= 0:
      pointerSize = layout.size
      pointerAlignment = layout.alignment
      break
  proc resolveOpaqueLayout(symbol: string, visiting: var seq[string]): AbiTypeEntry =
    if symbol notin layouts or symbol in visiting:
      fail("opaque storage has an unresolved or recursive layout: " & symbol)
    visiting.add symbol
    defer:
      visiting.setLen(visiting.len - 1)
    result = layouts[symbol]
    if result.baseTypeSymbol.len > 0 or result.inheritable or result.packed or
        result.union:
      fail("opaque storage does not support inherited, packed, or union layouts")
    case result.kind
    of "alias", "distinct", "range":
      let child = resolveOpaqueLayout(result.elementTypeSymbol, visiting)
      result.size = child.size
      result.alignment = child.alignment
    of "array":
      if result.arrayLength < 0:
        fail("opaque storage has an unresolved array length")
      let child = resolveOpaqueLayout(result.elementTypeSymbol, visiting)
      result.size = result.arrayLength * child.size
      result.alignment = child.alignment
    of "proc":
      if result.procInfo.callConv == "closure":
        fail("opaque storage does not support closures")
      result.size = pointerSize
      result.alignment = pointerAlignment
    of "pointer", "ref":
      result.size = pointerSize
      result.alignment = pointerAlignment
    of "sequence":
      # A Nim sequence is a managed pointer plus its length. Generic sequence
      # instances can reach BIF before the compiler fills in their layout.
      result.size = pointerSize * 2
      result.alignment = pointerAlignment
    of "object", "tuple":
      # Generic bodies can be serialized before getSize has populated their
      # offsets. Plain records use the compiler's declaration-order alignment
      # rules; validate the resulting storage against producer sizeof/alignof
      # before any calls cross the boundary.
      var size = 0'i64
      var alignment = 1'i64
      for part in result.record.mitems:
        if part.kind != nrField:
          fail("opaque storage does not support variant records")
        let child = resolveOpaqueLayout(part.field.typeSymbol, visiting)
        let offset =
          ((size + child.alignment - 1) div child.alignment) * child.alignment
        if part.field.offset >= 0 and part.field.offset != offset:
          fail("opaque storage has a nonstandard field offset: " & part.field.name)
        part.field.offset = offset
        part.field.size = child.size
        part.field.alignment = child.alignment
        size = offset + child.size
        alignment = max(alignment, child.alignment)
      size = max(1'i64, ((size + alignment - 1) div alignment) * alignment)
      if result.size >= 0 and result.size != size or
          result.alignment >= 0 and result.alignment != alignment:
        fail("opaque storage has a nonstandard record layout: " & symbol)
      result.size = size
      result.alignment = alignment
    else:
      discard
    if result.size < 0 or result.alignment <= 0:
      fail("opaque storage has unknown size/alignment: " & symbol)
    layouts[symbol] = result

  # Keep the exact primitive ABI shape (including floats and managed markers),
  # rather than substituting bytes which can change aggregate calling conventions.
  proc opaqueRecord(layout: AbiTypeEntry): seq[NativeRecordPart] =
    var slots: seq[NativeRecordPart]
    proc flatten(symbol: string, offset: int64, visiting: var seq[string]) =
      if symbol in visiting or symbol notin layouts:
        fail("opaque storage has an unresolved or recursive layout: " & symbol)
      visiting.add symbol
      defer:
        visiting.setLen(visiting.len - 1)
      let item = layouts[symbol]
      if item.baseTypeSymbol.len > 0 or item.inheritable or item.packed or item.union:
        fail("opaque storage does not support inherited, packed, or union layouts")
      var primitive: string
      case typeOrdinal(symbol)
      of ord(tyBool), ord(tyChar), ord(tyInt8), ord(tyUInt8):
        primitive = "uint8"
      of ord(tyInt16), ord(tyUInt16):
        primitive = "uint16"
      of ord(tyInt32), ord(tyUInt32):
        primitive = "uint32"
      of ord(tyInt), ord(tyUInt), ord(tyInt64), ord(tyUInt64):
        primitive = "uint64"
      of ord(tyFloat32):
        primitive = "float32"
      of ord(tyFloat), ord(tyFloat64):
        primitive = "float64"
      of ord(tyString):
        primitive = "string"
      of ord(tyPointer), ord(tyCstring):
        primitive = "pointer"
      else:
        discard
      if primitive.len == 0:
        case item.kind
        of "alias", "distinct", "range":
          flatten(item.elementTypeSymbol, offset, visiting)
          return
        of "pointer":
          primitive = "pointer"
        of "ref":
          primitive = "ref byte"
        of "sequence":
          primitive = "seq[byte]"
        of "enum", "set":
          if item.size notin [1'i64, 2, 4, 8]:
            fail("opaque storage requires a scalar enum/set layout")
          primitive = "uint" & $(item.size * 8)
        of "proc":
          if item.procInfo.callConv == "closure":
            fail("opaque storage does not support closures")
          primitive = "pointer"
        of "array":
          if item.arrayLength < 0 or item.elementTypeSymbol notin layouts:
            fail("opaque storage has an unresolved array")
          let stride = layouts[item.elementTypeSymbol].size
          for index in 0 ..< item.arrayLength:
            flatten(item.elementTypeSymbol, offset + index * stride, visiting)
          return
        of "object", "tuple":
          for part in item.record:
            if part.kind != nrField or part.field.offset < 0:
              fail("opaque storage does not support variants or unknown offsets")
            flatten(part.field.typeSymbol, offset + part.field.offset, visiting)
          return
        else:
          fail("unsupported opaque storage layout: " & item.kind)
      slots.add NativeRecordPart(
        kind: nrField,
        field: NativeField(
          name: "binnySlot" & $slots.len,
          storageType: primitive,
          offset: offset,
          size: item.size,
          alignment: item.alignment,
        ),
      )

    var visiting: seq[string]
    flatten(layout.typeSymbol, 0, visiting)
    result = slots

  var opaqueRefPayloads: Table[string, string]
  for opaque in opaqueExports:
    var found = false
    for typ in result.types.mitems:
      if typ.nifSymbol != opaque.nifSymbol:
        continue
      if typ.imported:
        fail("a type cannot be both imported and opaque: " & typ.name)
      if typ.opaque:
        fail("duplicate opaque type: " & typ.name)
      if typ.typeId in selectedOpaqueTypes:
        fail("opaque selectors resolve to the same ABI type: " & typ.name)
      var layout = layouts.getOrDefault(typ.typeId)
      var chain: seq[string]
      while layout.kind == "alias":
        if layout.typeSymbol in chain or layout.elementTypeSymbol notin layouts:
          fail("opaque alias has no concrete layout: " & typ.name)
        chain.add layout.typeSymbol
        layout = layouts[layout.elementTypeSymbol]
      typ.opaqueRef = layout.kind == "ref"
      if typ.opaqueRef:
        chain.add layout.typeSymbol
        if layout.elementTypeSymbol notin layouts:
          fail("opaque reference has no payload layout: " & typ.name)
        # A concrete generic instance and its realized ref body have different
        # compiler IDs but the same payload. Stop dependency traversal at every
        # equivalent reference, including the IDs carried by direct signatures.
        for candidate in layouts.values:
          if candidate.kind == "ref" and
              candidate.elementTypeSymbol == layout.elementTypeSymbol:
            if candidate.typeSymbol notin chain:
              chain.add candidate.typeSymbol
        layout = layouts[layout.elementTypeSymbol]
      else:
        chain.add layout.typeSymbol
      for symbol in chain:
        if symbol in selectedOpaqueTypes:
          fail("opaque selectors resolve to the same ABI type: " & typ.name)
        if symbol in opaqueTypes:
          fail("a type cannot be both imported and opaque: " & typ.name)
      if layout.kind notin ["object", "tuple"]:
        fail("opaque exports require a concrete record layout: " & typ.name)
      var visiting: seq[string]
      typ.opaqueRootRef = opaque.rootRef
      if typ.opaqueRootRef:
        if not typ.opaqueRef or layout.kind != "object":
          fail("opaque RootRef has no object payload: " & typ.name)
        # The producer compiler proved that the real ref inherits RootObj.
        # Only the reference travels across the ABI. Its RTTI remains in the
        # producer and contains the destructor and alignment of the actual type.
        opaqueRefPayloads[layout.typeSymbol] = typ.nifSymbol
        var ancestor = layout.baseTypeSymbol
        while ancestor.len > 0:
          if ancestor notin layouts or ancestor in visiting:
            fail("unresolved opaque reference ancestor of " & typ.name)
          visiting.add ancestor
          let base = layouts[ancestor]
          ancestor = if base.kind in ["ref", "alias"]: base.elementTypeSymbol
                     else: base.baseTypeSymbol
        typ.opaqueAncestors = visiting
      elif typ.opaqueRef:
        if not opaque.finalRef:
          fail("rebuild the producer for the opaque reference " & typ.name)
        if layout.inheritable or layout.baseTypeSymbol.len > 0:
          fail("opaque reference storage requires a final record: " & typ.name)
      else:
        layout = resolveOpaqueLayout(layout.typeSymbol, visiting)
      collectReferencedLayoutDependencies(
        layout,
        layouts,
        hiddenOpaqueDependencies,
        initTable[string, bool](),
        initTable[string, bool](),
      )
      for hook in description.hooks:
        if hook.typeSymbol in chain or hook.typeSymbol == typ.typeId or
            (not typ.opaqueRef and hook.typeSymbol == layout.typeSymbol):
          fail(
            "opaque exports cannot override custom/forbidden ownership hooks: " &
              typ.name
          )
      typ.opaque = true
      typ.kind = if typ.opaqueRef: ntRefObject else: ntObject
      typ.opaqueHookPrefix = opaque.hookPrefix
      if typ.opaqueRef:
        typ.opaqueSize = pointerSize
        typ.opaqueAlignment = pointerAlignment
        typ.record = @[]
      else:
        typ.opaqueSize = layout.size
        typ.opaqueAlignment = layout.alignment
        typ.record = opaqueRecord(layout)
      typ.baseTypeSymbol = ""
      typ.elementTypeSymbol = ""
      opaqueTypes[typ.typeId] = true
      selectedOpaqueTypes[typ.typeId] = typ.nifSymbol
      for symbol in chain:
        opaqueTypes[symbol] = true
        selectedOpaqueTypes[symbol] = typ.nifSymbol
        if symbol != typ.typeId and symbol notin typ.equivalentTypeSymbols:
          typ.equivalentTypeSymbols.add symbol
      found = true
    if not found and not opaque.inferred:
      fail("opaque type is absent from native ABI: " & opaque.typeName)
  var sharedRefPayloads: Table[string, tuple[symbol, module: string]]
  for shared in result.types:
    if shared.sharedRootRef:
      let payload = objectPayload(shared.typeId, layouts)
      if payload.len > 0:
        sharedRefPayloads[payload] = (shared.nifSymbol, shared.importModule)
  # A second declaration of a producer child has a different Nim RTTI token.
  # Children declared alongside the shared base can reuse the same import path.
  if sharedRefPayloads.len > 0:
    var inferred = false
    for typ in result.types.mitems:
      if typ.imported or typ.opaque: continue
      let payload = objectPayload(typ.typeId, layouts)
      if payload in opaqueRefPayloads: continue
      for ancestor in objectAncestors(payload, layouts):
        if ancestor in opaqueRefPayloads: break
        let base = sharedRefPayloads.getOrDefault(ancestor)
        # A stand-in's module is replaced, so a sibling cannot reuse its import.
        if base.symbol.len > 0 and symbolModule(base.symbol) == symbolModule(typ.nifSymbol) and
            not base.module.startsWith(standInModulePrefix):
          typ.applyTypeImport(importType(typ.name, base.module), layouts)
          inferred = true
          break
    if inferred:
      for symbol in importedTypeSymbols(result, layouts).keys:
        opaqueTypes[symbol] = true
  for typ in result.types.mitems:
    if typ.opaqueRootRef:
      var ancestors: seq[string]
      for payload in typ.opaqueAncestors:
        if payload in opaqueRefPayloads:
          ancestors.add opaqueRefPayloads[payload]
        elif payload in sharedRefPayloads:
          ancestors.add sharedRefPayloads[payload].symbol
      typ.opaqueAncestors = ancestors
  # Source aliases can name an already public dependency record. Retain the
  # selected opaque declaration as the canonical representation of that ABI ID,
  # rather than also exposing the original record under a second name.
  for typ in result.types.mitems:
    if typ.kind == ntAlias and typ.nifSymbol in signatureTypeSymbols and
        typ.typeId in selectedOpaqueTypes and not typ.opaque:
      # Contract source can refer to an alias after ABI canonicalization has
      # absorbed its compiler type ID into the opaque declaration.
      typ.elementTypeSymbol = selectedOpaqueTypes[typ.typeId]
      typ.typeId = typ.nifSymbol
  result.types = result.types.filterIt(it.opaque or it.typeId notin selectedOpaqueTypes)
  # The compiler can represent a plain alias of a shared reference as a
  # separate ref type. Its Nim declaration uses the existing reference type,
  # so walking the compiler layout would materialize that payload again.
  for typ in result.types:
    if typ.kind == ntAlias and not typ.imported:
      let payload = objectPayload(typ.typeId, layouts, requireRef = true)
      if payload in sharedRefPayloads or payload in opaqueRefPayloads:
        opaqueTypes[typ.typeId] = true
  # The standard library supplies these generic layouts. Their arguments
  # remain ABI dependencies, but their private storage declarations do not.
  for typ in importedGenericTypes.values:
    opaqueTypes[typ.typeId] = true

  for alias in preferredTypeAliases:
    if alias.layoutSymbol notin layouts:
      continue
    for typ in result.types:
      if typ.nifSymbol == alias.nifSymbol:
        var offered = layouts[alias.layoutSymbol]
        if offered.size < 0 and typ.size >= 0:
          offered.size = typ.size
        if offered.alignment < 0 and typ.alignment >= 0:
          offered.alignment = typ.alignment
        layouts[alias.layoutSymbol] = offered
        break

  var represented: Table[string, bool]
  for typ in result.types:
    represented[typ.typeId] = true
    for symbol in typ.equivalentTypeSymbols:
      represented[symbol] = true

  let compilerPaths = nativeCompilerSearchPaths(nimcacheDir)
  for module in description.modules:
    for config in defaultImports:
      let selector = includeProc(config.name, config.source)
      if selector.matchesNativeSource(module.sourcePath, sourceRoot, compilerPaths, config.name):
        var source = loadNativeBif(module.bifPath)
        for symbol, visibility, declaration in source.declarations:
          if visibility == ivExported and symbolModule(symbol) == module.identity and
              (config.name == "*" or symbolBase(symbol) == config.name) and
              declaration.tagIs("sd") and
              ["const", "proc", "func", "converter", "method"].anyIt(
                not declaration.findChildTag(it).cursorIsNil):
            let previous = defaults.imports.getOrDefault(symbol)
            if previous.len > 0 and previous != config.module:
              fail("conflicting native default imports for " & config.name)
            defaults.imports[symbol] = config.module
  for layout in layouts.values:
    for member in layout.enumValues:
      defaults.enums[member.nifSymbol] = layout.typeSymbol
  for item in description.procs:
    defaults.routines[item.nifSymbol] = true

  # Stand-in field defaults are typed expressions like parameter defaults.
  for typ in result.types.mitems:
    if not typ.standIn: continue
    let declaration = findSemanticDeclaration(modules, typ.nifSymbol)
    if declaration.cursorIsNil: continue
    for field in declaration.ownFields:
      if field.exported and not field.default.tagIs("empty"):
        typ.standInDefaultExprs.add (field.name,
          readDefaultExpr(field.default, defaults, layouts))

  for item in description.procs:
    let nifSymbol = item.nifSymbol
    let declaration = findSemanticDeclaration(modules, nifSymbol)
    if declaration.cursorIsNil:
      fail("semantic declaration not found for " & nifSymbol)
    var routine = parseNativeProc(declaration, item, layouts, modules, addr defaults)
    routine.declaringSource = module_sources.getOrDefault(symbolModule(item.nifSymbol))
    if declaration.findChildTag("td").cursorIsNil:
      readSharedProcDefaults(routine, modules, defaults, layouts)
    routine.returnTypeSymbol = item.resolvedReturnTypeSymbol
    routine.returnByVar = typeOrdinal(routine.returnTypeSymbol) == ord(tyVar)
    routine.returnByLent = typeOrdinal(routine.returnTypeSymbol) == ord(tyLent)
    result.procs.add routine

  for item in description.hooks:
    let declaration = findSemanticDeclaration(modules, item.nifSymbol)
    if declaration.cursorIsNil:
      fail("semantic hook declaration not found for " & item.nifSymbol)
    result.hooks.add NativeHook(
      typeSymbol: item.typeSymbol,
      kind: item.kind,
      status: item.status,
      procInfo: parseNativeProc(
        declaration,
        AbiProcEntry(
          nifSymbol: item.nifSymbol, cSymbol: item.cSymbol, returnLowering: nlDirect
        ),
        layouts, modules,
      ),
    )

  for procInfo in result.procs.mitems:
    unwrapSignatureTypes(procInfo, layouts)
  for hook in result.hooks.mitems:
    unwrapSignatureTypes(hook.procInfo, layouts)
  for layout in layouts.mvalues:
    if layout.kind == "proc":
      unwrapSignatureTypes(layout.procInfo, layouts)

  var skipInternalTypes: Table[string, bool]

  # A stand-in pads its private fields and `case` sections, like an opaque
  # payload. Types only that storage uses, such as a private subclass in a
  # private table, stay in the producer. Stand-ins, shared roots and imported
  # declarations keep their own treatment, so the walk stops at them.
  var declaredTypes: Table[string, bool]
  for typ in result.types:
    if typ.standIn or typ.sharedRootRef or
        typ.imported and typ.kind != ntImportedGeneric:
      for symbol in [typ.typeId, typ.nifSymbol, objectPayload(typ.typeId, layouts)]:
        if symbol.len > 0:
          declaredTypes[symbol] = true
      for symbol in typ.equivalentTypeSymbols:
        declaredTypes[symbol] = true
  var paddedTypes: Table[string, bool]
  for typ in result.types:
    if not typ.standIn:
      continue
    for part in typ.record:
      case part.kind
      of nrField:
        if not part.field.exported:
          collectReferencedType(
            part.field.typeSymbol, layouts, paddedTypes, skipInternalTypes, declaredTypes
          )
      of nrCase:
        collectReferencedRecordDependencies(
          @[part], layouts, paddedTypes, skipInternalTypes, declaredTypes
        )
  var previousPaddedCount = -1
  while previousPaddedCount != paddedTypes.len:
    previousPaddedCount = paddedTypes.len
    for typ in result.types:
      if typ.kind == ntImportedGeneric and typ.typeId in paddedTypes:
        for argument in typ.genericArguments:
          collectReferencedType(
            argument, layouts, paddedTypes, skipInternalTypes, declaredTypes
          )
  for symbol in paddedTypes.keys:
    if symbol notin declaredTypes:
      hiddenOpaqueDependencies[symbol] = true

  var requiredTypes: Table[string, bool]
  for typ in result.types:
    let moduleIdentity = symbolModule(typ.nifSymbol)
    let isSignatureType =
      typ.nifSymbol in signatureTypeSymbols or typ.typeId in signatureTypeSymbols
    # A generic instance belongs to whichever module realized it, often in a
    # private proc. It is required only where a signature or mirrored field uses it.
    let isMaterializedSemanticType =
      typ.kind notin {ntAlias, ntImportedGeneric} and
      moduleIdentity in applicationModules and
      typ.nifSymbol notin unusedInferredTypes and
      (typ.opaque or typ.typeId notin hiddenOpaqueDependencies)
    if typ.opaqueRef or typ.sharedRootRef or isSignatureType or isMaterializedSemanticType:
      if moduleIdentity.len > 0 and moduleIdentity in skipSystemModuleTypeSymbols:
        continue
      collectReferencedType(
        typ.typeId, layouts, requiredTypes, skipInternalTypes, opaqueTypes
      )
      if not typ.imported and typ.kind == ntArray:
        collectReferencedType(
          typ.indexTypeSymbol, layouts, requiredTypes, skipInternalTypes, opaqueTypes
        )
    # A stand-in spells its exported fields, even those no routine mentions.
    if typ.standIn:
      for part in typ.record:
        if part.kind == nrField and part.field.exported:
          collectReferencedType(
            part.field.typeSymbol, layouts, requiredTypes, skipInternalTypes, opaqueTypes
          )

  for procInfo in result.procs:
    collectReferencedType(
      procInfo.returnTypeSymbol, layouts, requiredTypes, skipInternalTypes, opaqueTypes
    )
    for param in procInfo.params:
      collectReferencedType(
        param.typeSymbol, layouts, requiredTypes, skipInternalTypes, opaqueTypes
      )
  for hook in result.hooks:
    collectReferencedType(
      hook.procInfo.returnTypeSymbol, layouts, requiredTypes, skipInternalTypes, opaqueTypes
    )
    for param in hook.procInfo.params:
      collectReferencedType(
        param.typeSymbol, layouts, requiredTypes, skipInternalTypes, opaqueTypes
      )
  for symbol in signatureTypeSymbols.keys:
    requiredTypes[symbol] = true

  # A client routine's filled arguments can name an imported type that no
  # exported signature uses. Keep its original declaration for the default.
  var importedDefaultTypes = importedTypeSymbols(result, layouts)
  for typ in unmaterializedTypes:
    if typ.imported:
      importedDefaultTypes[typ.typeId] = true
      importedDefaultTypes[typ.nifSymbol] = true
      for symbol in typ.equivalentTypeSymbols:
        importedDefaultTypes[symbol] = true
  for routine in result.procs:
    for param in routine.params:
      collectImportedDefaultTypes(param.defaultExpr, importedDefaultTypes, requiredTypes)
  for typ in result.types:
    for field in typ.standInDefaultExprs:
      collectImportedDefaultTypes(field[1], importedDefaultTypes, requiredTypes)

  collectReferencedApiDependencies(
    result.types, layouts, requiredTypes, skipInternalTypes, opaqueTypes
  )

  var semanticTypeSymbols: Table[string, string]
  for typ in result.types:
    if typ.nifSymbol.len > 0 and typ.typeId.len > 0:
      semanticTypeSymbols[typ.nifSymbol] = typ.typeId
  for alias in preferredTypeAliases:
    if alias.layoutSymbol.len > 0:
      semanticTypeSymbols[alias.nifSymbol] = alias.layoutSymbol
  let preferredLayoutNames = collectPreferredLayoutNames(
    preferredTypeAliases, semanticTypeSymbols, layouts, requiredTypes
  )

  for typ in unmaterializedTypes:
    if typ.typeId in requiredTypes or typ.nifSymbol in requiredTypes:
      result.types.add typ
      represented[typ.typeId] = true

  for describedLayout in description.types:
    let layout = layouts[describedLayout.typeSymbol]
    let hasUnresolvedElement =
      layout.elementTypeSymbol in layouts and
      layouts[layout.elementTypeSymbol].kind in ["genericbody", "genericinvocation"]
    let hasMissingTupleFields =
      layout.kind == "tuple" and layout.size > 0 and layout.record.len == 0
    if layout.typeSymbol notin represented and (
      layout.size >= 0 or layout.arrayLength >= 0 or
      layout.kind == "array" and layout.indexTypeSymbol.len > 0 and
      layout.elementTypeSymbol.len > 0 or layout.kind in [
        "alias", "openarray", "varargs", "sequence", "set", "uncheckedarray"
      ] or layout.kind in ["object", "tuple"] and layout.record.len > 0 or
      layout.kind in ["distinct", "pointer", "ref"] and layout.elementTypeSymbol.len > 0 or
      layout.kind == "range" and layout.rangeLow.len > 0 and layout.rangeHigh.len > 0 or
      layout.kind == "proc" and layout.procInfo.nifSymbol.len > 0
    ) and layout.kind.isMaterializedKind and layout.typeSymbol in requiredTypes and
        not hasUnresolvedElement and not hasMissingTupleFields:
      if layout.typeSymbol in preferredLayoutNames:
        let preferredName = preferredLayoutNames[layout.typeSymbol]
        if preferredName in preferredTypeIndexes:
          let index = preferredTypeIndexes[preferredName]
          if result.types[index].kind == ntAlias and
              result.types[index].elementTypeSymbol == result.types[index].typeId:
            let alias = result.types[index]
            var resolved = typeFromLayout(layout)
            resolved.name = preferredName
            resolved.nifSymbol = alias.nifSymbol
            resolved.equivalentTypeSymbols = alias.equivalentTypeSymbols
            if alias.typeId notin resolved.equivalentTypeSymbols:
              resolved.equivalentTypeSymbols.add alias.typeId
            result.types[index] = resolved
          elif layout.typeSymbol notin result.types[index].equivalentTypeSymbols:
            result.types[index].equivalentTypeSymbols.add layout.typeSymbol
        else:
          var typ = typeFromLayout(layout)
          typ.name = preferredName
          result.types.add typ
          preferredTypeIndexes[preferredName] = result.types.high
      else:
        result.types.add typeFromLayout(layout)
      represented[layout.typeSymbol] = true

  var publicTypes: seq[NativeType]
  for typ in result.types:
    var required = typ.typeId in requiredTypes or typ.nifSymbol in requiredTypes
    for symbol in typ.equivalentTypeSymbols:
      if symbol in requiredTypes:
        required = true
        break
    if required or (typ.imported and typ.exported and typ.typeId notin layouts):
      publicTypes.add typ
  result.types = publicTypes
  proc requiredByRoutines(typ: NativeType): string =
    # Compute provenance only on failure, following the same closure as emission.
    var routines: seq[string]
    for item in description.procs:
      var dependencies: Table[string, bool]
      collectReferencedType(
        item.returnTypeSymbol, layouts, dependencies, skipInternalTypes, opaqueTypes
      )
      for param in item.params:
        collectReferencedType(
          param.typeSymbol, layouts, dependencies, skipInternalTypes, opaqueTypes
        )
      collectReferencedApiDependencies(
        publicTypes, layouts, dependencies, skipInternalTypes, opaqueTypes
      )
      if typ.typeId notin dependencies and typ.nifSymbol notin dependencies and
          not typ.equivalentTypeSymbols.anyIt(it in dependencies):
        continue
      let declaration = findSemanticDeclaration(modules, item.nifSymbol)
      var kind = "proc"
      for candidate in ["proc", "func", "method", "converter", "iterator"]:
        if not declaration.findChildTag(candidate).cursorIsNil:
          kind = candidate
          break
      var source = symbolModule(item.nifSymbol)
      for module in description.modules:
        if module.identity == source:
          source = relativePath(
            expandFilename(module.sourcePath), expandFilename(sourceRoot)
          ).replace('\\', '/')
          break
      routines.add kind & " " & symbolBase(item.nifSymbol) & " (" & source & ")"
    if routines.len > 0:
      routines.sort()
      result = " Required by " & routines.join(", ") & "."
  if opaqueRefPayloads.len > 0 or sharedRefPayloads.len > 0:
    for typ in publicTypes:
      if typ.opaque or typ.imported or typ.typeId in opaqueTypes:
        continue
      # A concrete derived record needs the base payload's physical layout.
      # A private intermediate reachable only through opaque refs is never
      # emitted, so only check types retained for the consumer.
      let payload = objectPayload(typ.typeId, layouts)
      # Name an anonymous payload by its source declaration, not the
      # generated `NativeAbi` name.
      var name = typ.name
      if name.startsWith("NativeAbi") and payload in layouts and
          layouts[payload].semanticTypeSymbol.len > 0:
        name = symbolBase(layouts[payload].semanticTypeSymbol).split(':')[0]
      for ancestor in objectAncestors(payload, layouts):
        if ancestor in opaqueRefPayloads:
          fail(
            "concrete type " & name & " inherits from opaque " &
            symbolBase(opaqueRefPayloads[ancestor]) &
            ". Select the derived reference in opaqueTypes." & requiredByRoutines(typ)
          )
        if ancestor in sharedRefPayloads:
          fail("concrete type " & name & " inherits from shared " &
            symbolBase(sharedRefPayloads[ancestor].symbol) &
            ". Select its original declaration in typeImports or its reference in opaqueTypes." &
            requiredByRoutines(typ))
  # Anonymous ref objects need the compiler's ``tyRef`` symbol mapped to
  # their payload declaration. Keep named ref objects as the canonical type;
  # mapping their ref symbol to a second declaration would replace that name.
  var named_ref_types: Table[string, bool]
  for typ in result.types:
    if typ.kind == ntRefObject:
      named_ref_types[typ.typeId] = true
  for refLayout in description.types:
    let layout = layouts[refLayout.typeSymbol]
    if layout.typeSymbol notin requiredTypes or
        layout.typeSymbol in represented or
        layout.typeSymbol in named_ref_types or layout.kind != "ref" or
        layout.elementTypeSymbol notin layouts or
        layouts[layout.elementTypeSymbol].kind != "object":
      continue
    for typ in result.types.mitems:
      if typ.typeId == layout.elementTypeSymbol:
        if typ.kind == ntObject:
          typ.kind = ntRefObject
        if layout.typeSymbol notin typ.equivalentTypeSymbols:
          typ.equivalentTypeSymbols.add layout.typeSymbol

proc readModuleSource*(path: string): string =
  var module = loadNativeBif(path)
  var cursor = module.buf.beginRead()
  let sourceNode = cursor.findDescendantTag("modulesrc")
  let source = sourceNode.findChildKind(StrLit)
  if not source.cursorIsNil:
    result = source.strVal
  cursor.endRead()

proc findSemanticBif*(nimcacheDir, sourcePath: string): string =
  result = findSemanticBifPath(nimcacheDir, sourcePath)

proc readBifNativeBindings*(
    nimcacheDir, sourceRoot, sourcePath, libraryName: string,
    exportConfig = NativeExportConfig(),
): tuple[api: NativeApi, projections: seq[PublicNativeProjection]] =
  ## Reconstructs a native API from semantic BIF and compiler C artifacts.
  let
    bifPath = findSemanticBif(nimcacheDir, sourcePath)
    initSymbol = nativeInitSymbol(libraryName, bifPath)
    selectedRoutines = publicRoutineSymbols(
      nimcacheDir, sourceRoot, exportConfig, sourcePath, includeBorrowed = true)
    routineSymbols = selectedRoutines.filterIt(not it.borrowedRoutine)
    nativeHooks = nativeHookSymbols(nimcacheDir, sourceRoot)
  var allSymbols = routineSymbols
  var hookSymbolIndexes: seq[tuple[hookIndex: int, symbolIndex: int]]
  for hookIndex, hook in nativeHooks:
    if not hook.forbidden:
      hookSymbolIndexes.add((hookIndex, allSymbols.len))
      allSymbols.add NativeExportSymbol(
        sourcePath: hook.sourcePath, nifSymbol: hook.nifSymbol
      )
  let resolvedSymbols = resolveNativeSymbols(nimcacheDir, allSymbols)
  var routines = resolvedSymbols[0 ..< routineSymbols.len]
  for routine in selectedRoutines:
    if routine.borrowedRoutine:
      var borrowed = routine
      borrowed.mayRaise = false
      routines.add borrowed
  var hooks = nativeHooks
  for (hookIndex, symbolIndex) in hookSymbolIndexes:
    hooks[hookIndex].cSymbol = resolvedSymbols[symbolIndex].cSymbol
  let description = bifNativeDescription(
    nimcacheDir, sourceRoot, libraryName, initSymbol, routines, hooks
  )
  # Infer descendant types once; the opaque export scan reuses the result.
  let inferred = exportConfig.inferNativeTypes(nimcacheDir, sourceRoot, sourcePath)
  let selectedTypes = compiledOpaqueExports(
    nimcacheDir, sourceRoot, sourcePath, inferred.config, includeShared = true,
    configInferred = true,
  )
  result.projections = selectedPublicNativeDeclarations(nimcacheDir, sourceRoot, sourcePath, exportConfig)
  result.api = buildNativeApi(
    nimcacheDir,
    bifPath,
    description,
    inferred.config.typeImports,
    selectedTypes.filterIt(not it.subclassable),
    inferred.unused,
    sourceRoot,
    exportConfig.defaultImports,
    result.projections,
  )
  for shared in selectedTypes:
    if not shared.subclassable: continue
    if not shared.rootRef:
      fail("subclassable native type must be a RootRef: " & shared.typeName)
    var matched = false
    for typ in result.api.types.mitems:
      if typ.nifSymbol == shared.nifSymbol and typ.imported:
        typ.sharedRootRef = true
        typ.sharedHookPrefix = shared.hookPrefix
        typ.standIn = shared.standIn
        typ.standInFields = shared.fieldNames
        typ.standInDefaults = shared.fieldDefaults
        matched = true
    if not matched and not shared.inferred:
      fail("subclassable native type was not imported: " & shared.typeName)
  if result.api.procs.anyIt(it.mayRaise):
    result.api.exceptionBridgeSymbol = nativeExceptionBridgeSymbol(nimcacheDir)
    if result.api.exceptionBridgeSymbol.len == 0:
      fail(
        "raising native exports require a prepared goto exception bridge"
      )

proc readBifNativeApi*(
    nimcacheDir, sourceRoot, sourcePath, libraryName: string,
    exportConfig = NativeExportConfig(),
): NativeApi =
  ## Reads the ABI alone when generated Nim declarations are not needed by the caller.
  readBifNativeBindings(nimcacheDir, sourceRoot, sourcePath, libraryName, exportConfig).api
