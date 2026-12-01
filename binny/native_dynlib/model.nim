type
  NativeLoweringMode* = enum
    nlVoid
    nlDirect
    nlIndirect
    nlPointer

  NativeTypeKind* = enum
    ntObject
    ntRefObject
    ntEnum
    ntAlias
    ntDistinct
    ntArray
    ntSequence
    ntSet
    ntTuple
    ntOpenArray
    ntRange
    ntProc
    ntImportedGeneric
    ntPointer
    ntRef
    ntUncheckedArray
    ntVarargs

  NativeEnumValue* = object
    name*: string
    nifSymbol*: string
    ordinal*: int64
    display*: string ## Custom `$` string, when the declaration gives one.

  NativeField* = object
    name*: string
    typeSymbol*: string
    exported*: bool
    offset*: int64
    size*: int64
    alignment*: int64
    managed*: bool
    discriminant*: bool
    storageType*: string ## Primitive ABI shape of a private opaque storage slot.

  NativeRecordPartKind* = enum
    nrField
    nrCase

  NativeRecordPart* = ref object
    case kind*: NativeRecordPartKind
    of nrField:
      field*: NativeField
    of nrCase:
      discriminant*: NativeField
      branches*: seq[NativeBranch]

  NativeBranch* = object
    index*: int
    isElse*: bool
    selectors*: seq[string]
    record*: seq[NativeRecordPart]

  NativeType* = object
    name*: string
    nifSymbol*: string
    typeId*: string
    kind*: NativeTypeKind
    baseTypeSymbol*: string
    indexTypeSymbol*: string
    elementTypeSymbol*: string
    anonymousObjectPointer*: bool ## Named pointer with an opaque anonymous object payload.
    ## Routine applied to each argument of ``varargs[T, conversion]``.
    varargsConverter*: string
    arrayLength*: int64
    rangeLow*, rangeHigh*: string ## Resolved literals in the range's base type.
    size*: int64
    alignment*: int64
    layoutFingerprint*: string
    inheritable*: bool
    packed*: bool
    union*: bool
    importModule*: string
    ## True when ``importModule`` supplies the type declaration itself.
    imported*: bool
    ## True when an explicitly imported type should be re-exported.
    exported*: bool
    ## A private source type needed by a projected contract signature.
    privateContractType*: bool
    ## Signature for anonymous proc types. These are rendered inline instead
    ## of emitted as standalone declarations.
    procInfo*: NativeProc
    genericOrigin*: string ## Semantic declaration underlying a configured generic import.
    genericArguments*: seq[string]
    equivalentTypeSymbols*: seq[string]
    enumValues*: seq[NativeEnumValue]
    record*: seq[NativeRecordPart]
    sharedRootRef*: bool
    sharedHookPrefix*: string
    ## Consumers receive a generated declaration with the producer's runtime
    ## identity. ``importModule`` names it once the generator places it.
    standIn*: bool
    standInFields*: seq[string] ## Exported own fields with producer layout probes.
    standInDefaults*: seq[tuple[name, value: string]] ## See ``NativeOpaqueExport``.
    standInDefaultExprs*: seq[tuple[name: string, expression: NativeDefault]]
    declaringSource*: string ## Absolute producer source of an imported type.
    baseSemanticSymbol*: string ## Declaration a stand-in inherits from.
    opaque*: bool
    opaqueRef*: bool
    opaqueRootRef*: bool ## A producer-owned reference with dynamic RTTI.
    opaqueAncestors*: seq[string] ## Selected opaque ancestor declarations.
    opaqueHookPrefix*: string
    opaqueSize*, opaqueAlignment*: int64

  NativeDefaultKind* = enum
    ndLiteral, ndCast, ndEnum, ndSet, ndImport, ndRoutine, ndCall, ndConstruct, ndList,
    ndSystem

  NativeDefault* = ref object
    ## A resolved expression that can be reconstructed in a generated client.
    kind*: NativeDefaultKind
    value*: string
    typeSymbol*: string
    importModule*: string
    children*: seq[NativeDefault]

  NativeParam* = object
    name*: string
    nifSymbol*: string ## Semantic declaration of this parameter, when available.
    typeSymbol*: string
    byVar*: bool
    bySink*: bool ## Transfers ownership; callers copy only when later reads require it.
    lowering*: NativeLoweringMode
    hiddenLengthCount*: int
    defaultValue*: string ## A client-safe literal or enum member.
    defaultIsEnum*: bool
    defaultExpr*: NativeDefault

  NativeProc* = object
    declaringSource*: string ## Producer source used in rendering diagnostics.
    genericOrigin*: string
    name*: string
    nifSymbol*: string
    cSymbol*: string
    returnTypeSymbol*: string
    returnByVar*: bool
    returnByLent*: bool ## Borrows the result without transferring ownership.
    returnLowering*: NativeLoweringMode
    callConv*: string
    closureEnv*: bool
    iteratorRoutine*: bool
    borrowedRoutine*: bool ## Local borrowing declaration, without a dylib symbol.
    varargs*: bool
    discardable*: bool
    mayRaise*: bool
    params*: seq[NativeParam]
    unresolvedParams*: seq[string] ## Missing compiler declarations for formal references.

  NativeHookStatus* = enum
    nhCustom
    nhForbidden

  NativeHook* = object
    typeSymbol*: string
    kind*: string
    status*: NativeHookStatus
    procInfo*: NativeProc

  NativeApi* = object
    libraryName*: string
    initSymbol*: string
    exceptionBridgeSymbol*: string
    types*: seq[NativeType]
    hooks*: seq[NativeHook]
    procs*: seq[NativeProc]

const standInModulePrefix* = "binny-stand-in:"

# Both generated modules evaluate this expression using their own build flags.
# Bits 29 and 30 distinguish virtual method tables and 4-byte allocator alignment
# while preserving the default ABI value on 32- and 64-bit targets.
const rootRefAbiExpression* =
  "((NimMajor * 1000000 + NimMinor * 1000 + NimPatch) * 16" &
  " + ord(defined(gcAtomicArc)) + 2 * ord(compileOption(\"threads\"))" &
  " + 4 * ord(defined(nimArcIds)) + 8 * ord(defined(nimArcDebug))" &
  " + (ord(compileOption(\"experimental\", \"vtables\")) shl 29)" &
  " + (ord(defined(nimMemAlignTiny)) shl 30))"

# The import names only the fields we use. Taking their actual C addresses
# includes any optional runtime fields before the virtual method table.
const nativeTypeInfoDeclarations* = """
type BinnyTypeInfo {.importc: "TNimTypeV2", nodecl.} = object
  depth: int16
  display: ptr UncheckedArray[uint32]
  vTable: UncheckedArray[pointer]
proc binnyTypeInfo[T](value: T): ptr BinnyTypeInfo {.magic: "GetTypeInfoV2", noSideEffect.}
proc binnyVTableOffset(info: ptr BinnyTypeInfo): int {.inline.} =
  cast[int](addr info.vTable) - cast[int](info)
"""
