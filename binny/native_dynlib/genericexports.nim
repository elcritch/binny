## Concrete generic specialization evidence from semantic compiler symbols.

import std/[sets, strutils, tables]
import nif/[bif, nifcoreparse, nifqueries]
import "$nim"/compiler/astdef

type
  GenericExportError* = object of ValueError
  GenericType = object
    kind: TTypeKind
    nominal: string
    sons: seq[string]
    formals: Cursor
  GenericEvidence* = object
    types: Table[string, GenericType]
    declarations: Table[string, Cursor]
    publicTypes: HashSet[string]
    sources*: Table[string, string]
    offers: Table[string, seq[string]]

proc fail(message: string) {.noreturn.} =
  raise newException(GenericExportError, message)

func moduleId(symbol: string): string = symbol.rsplit('.', 1)[^1]

proc typeSymbol(node: Cursor): string =
  if node.kind in {Symbol, SymbolDef}:
    result = node.symName
  elif node.tagIs("td"):
    result = node.findChildKind(SymbolDef).symName

proc lastCompilerTypeSon*(node: Cursor): string =
  let arguments = node.findChildTag("genericargs")
  if arguments.cursorIsNil:
    let son = node.findLastChildKind(Symbol)
    if not son.cursorIsNil:
      result = son.symName
  else:
    var son = arguments.childCursor()
    while son.hasMore:
      result = son.typeSymbol
      son.skip

proc collectTypes(node: Cursor, types: var Table[string, GenericType]) =
  if node.kind != TagLit:
    return
  if node.tagIs("td"):
    var parts: seq[Cursor]
    var child = node.childCursor()
    while child.hasMore:
      parts.add child
      child.skip
    let symbol = parts[0].symName
    let ordinal = parseInt(symbol[2 ..< symbol.find('.', 2)])
    if parts.len < 16 or ordinal notin ord(low(TTypeKind))..ord(high(TTypeKind)):
      fail("invalid generic specialization type: " & symbol)
    var typ = GenericType(kind: TTypeKind(ordinal))
    if typ.kind == tyProc:
      typ.formals = node.findChildTag("formalparams")
    if parts[11].kind == Symbol:
      typ.nominal = parts[11].symName
    elif parts[11].tagIs("sd"):
      typ.nominal = parts[11].findChildKind(SymbolDef).symName
    for index in 16..<parts.len:
      if parts[index].tagIs("genericargs"):
        var argument = parts[index].childCursor()
        while argument.hasMore:
          typ.sons.add argument.typeSymbol
          argument.skip
      else:
        typ.sons.add parts[index].typeSymbol
    types[symbol] = typ
  var child = node.childCursor()
  while child.hasMore:
    collectTypes(child, types)
    child.skip

proc addModule*(evidence: var GenericEvidence, module: var BifModule, identity, source: string) =
  evidence.sources[identity] = source
  for symbol, visibility, declaration in module.declarations:
    if symbol.moduleId == identity and declaration.tagIs("sd"):
      evidence.declarations[symbol] = declaration
      if visibility == ivExported and not declaration.findChildTag("type0").cursorIsNil:
        evidence.publicTypes.incl symbol
  var root = module.buf.beginRead()
  collectTypes(root, evidence.types)
  var child = root.childCursor()
  while child.hasMore:
    if child.tagIs("offer"):
      var parts = child.childCursor()
      parts.skip # original public generic symbol
      let instance = parts.symName
      parts.skip
      let count = int(parts.intVal)
      parts.skip
      var arguments: seq[string]
      for _ in 0..<count:
        arguments.add parts.symName
        parts.skip
      evidence.offers[instance] = arguments
    child.skip
  root.endRead()

proc instantiatedFrom*(declaration: Cursor): string =
  # ast2nif.writeSymDef ends with constraint, instantiatedFrom, transformedBody.
  var parts: seq[Cursor]
  var child = declaration.childCursor()
  while child.hasMore:
    parts.add child
    child.skip
  if parts.len >= 3 and parts[^2].kind == Symbol:
    result = parts[^2].symName

proc declarationType*(declaration: Cursor): string =
  ## Resolves a declaration's type identity, including references to shared types.
  let descriptor = declaration.findChildTag("td")
  if not descriptor.cursorIsNil:
    return descriptor.typeSymbol
  var child = declaration.childCursor()
  while child.hasMore:
    if child.kind == Symbol and child.symName.startsWith("`t"):
      return child.symName
    child.skip

proc genericParameters(evidence: GenericEvidence, declaration: Cursor): seq[string] =
  var routine = declaration.childCursor()
  while routine.hasMore:
    if routine.kind != TagLit or
        routine.tagName notin ["proc", "func", "method", "converter", "iterator"]:
      routine.skip
      continue
    let parameters = routine.findChildTag("genericparams")
    if parameters.cursorIsNil:
      routine.skip
      continue
    var child = parameters.childCursor()
    while child.hasMore:
      if child.kind == Symbol:
        let parameter = evidence.declarations.getOrDefault(child.symName)
        if not parameter.cursorIsNil:
          result.add parameter.declarationType
      elif child.tagIs("sd"):
        result.add child.declarationType
      child.skip
    return

proc bindTypes(evidence: GenericEvidence, formal, actual: string,
    parameters: HashSet[string], bindings: var Table[string, string]) =
  if formal in parameters:
    if formal in bindings and bindings[formal] != actual:
      fail("conflicting compiler generic bindings for " & formal)
    bindings[formal] = actual
    return
  if formal notin evidence.types or actual notin evidence.types:
    return
  let expected = evidence.types[formal]
  let concrete = evidence.types[actual]
  var concrete_sons = concrete.sons
  if expected.kind == tyGenericInvocation and concrete.kind == tyGenericInst:
    concrete_sons.setLen(concrete_sons.len - 1)
  elif expected.kind != concrete.kind:
    return
  if expected.sons.len != concrete_sons.len:
    return
  for index, son in expected.sons:
    evidence.bindTypes(son, concrete_sons[index], parameters, bindings)

proc typeExpression(evidence: GenericEvidence, symbol: string,
    sources: var seq[string], visiting: var HashSet[string],
    allowPrivateNominals = false): string =
  if symbol notin evidence.types or symbol in visiting:
    fail("cannot render compiler generic argument " & symbol)
  visiting.incl symbol
  defer: visiting.excl symbol
  let typ = evidence.types[symbol]
  let named = typ.nominal in evidence.publicTypes or
    (allowPrivateNominals and typ.nominal in evidence.declarations and
     not evidence.declarations[typ.nominal].findChildTag("type0").cursorIsNil)
  if named and typ.kind notin {tyGenericInst, tyGenericInvocation}:
    let identity = typ.nominal.moduleId
    let source = evidence.sources[identity]
    if source notin sources: sources.add source
    let name = typ.nominal.split('.')[0]
    return "binnyGenericModule_" & identity & ".`" & name & "`"
  case typ.kind
  of tyBool: result = "bool"
  of tyChar: result = "char"
  of tyInt: result = "int"
  of tyInt8: result = "int8"
  of tyInt16: result = "int16"
  of tyInt32: result = "int32"
  of tyInt64: result = "int64"
  of tyUInt: result = "uint"
  of tyUInt8: result = "uint8"
  of tyUInt16: result = "uint16"
  of tyUInt32: result = "uint32"
  of tyUInt64: result = "uint64"
  of tyFloat: result = "float"
  of tyFloat32: result = "float32"
  of tyFloat64: result = "float64"
  of tyString: result = "string"
  of tyCstring: result = "cstring"
  of tyPointer: result = "pointer"
  of tyAlias:
    result = evidence.typeExpression(typ.sons[^1], sources, visiting, allowPrivateNominals)
  of tyTypeDesc:
    if typ.sons.len == 0:
      fail("generic argument " & symbol & " is an unconstrained typedesc")
    result = "typedesc[" & evidence.typeExpression(typ.sons[^1], sources, visiting, allowPrivateNominals) & "]"
  of tyGenericInst, tyGenericInvocation:
    result = evidence.typeExpression(typ.sons[0], sources, visiting, allowPrivateNominals) & "["
    let limit = typ.sons.len - ord(typ.kind == tyGenericInst)
    for index in 1..<limit:
      if index > 1: result.add ", "
      result.add evidence.typeExpression(typ.sons[index], sources, visiting, allowPrivateNominals)
    result.add "]"
  of tySequence, tySet, tyUncheckedArray, tyPtr, tyRef, tyVar, tyLent, tySink,
      tyOpenArray, tyVarargs:
    let container = case typ.kind
      of tySequence: "seq["
      of tySet: "set["
      of tyUncheckedArray: "UncheckedArray["
      of tyPtr: "ptr "
      of tyVar: "var "
      of tyLent: "lent "
      of tySink: "sink "
      of tyOpenArray: "openArray["
      of tyVarargs: "varargs["
      else: "ref "
    result = container & evidence.typeExpression(typ.sons[^1], sources, visiting, allowPrivateNominals)
    if container.endsWith("["): result.add "]"
  else:
    let declared = if typ.nominal.len > 0: " declared as " & typ.nominal.split('.')[0] else: ""
    fail("generic argument " & symbol & " (" & $typ.kind & declared &
      ") needs a public type declaration")

proc formalSignatureTypes(evidence: GenericEvidence, formals: Cursor): seq[string] =
  if formals.cursorIsNil:
    return
  var child = formals.childCursor()
  child.skip # flags
  result.add child.typeSymbol
  child.skip # result
  while child.hasMore:
    let parameter =
      if child.kind == Symbol: evidence.declarations.getOrDefault(child.symName)
      else: child
    if not parameter.cursorIsNil and parameter.tagIs("sd") and
        not parameter.findChildTag("param").cursorIsNil:
      result.add parameter.declarationType
    child.skip

proc signatureTypes(evidence: GenericEvidence, declaration: Cursor): seq[string] =
  let descriptor = declaration.findChildTag("td")
  if descriptor.cursorIsNil:
    let symbol = declaration.declarationType
    if symbol in evidence.types and evidence.types[symbol].kind == tyProc:
      let typ = evidence.types[symbol]
      if not typ.formals.cursorIsNil:
        return evidence.formalSignatureTypes(typ.formals)
      return typ.sons
    return
  result = evidence.formalSignatureTypes(descriptor.findChildTag("formalparams"))

proc returnTypeNominals*(evidence: GenericEvidence, declaration: Cursor): seq[string] =
  ## Named identities of the direct return type, following aliases and generic
  ## instances without inspecting their arguments or implementation fields.
  let signature = evidence.signatureTypes(declaration)
  if signature.len == 0:
    return
  var symbol = signature[0]
  var visited: HashSet[string]
  while symbol in evidence.types and symbol notin visited:
    visited.incl symbol
    let typ = evidence.types[symbol]
    if typ.nominal.len > 0 and typ.nominal notin result:
      result.add typ.nominal
    case typ.kind
    of tyGenericInst, tyGenericInvocation:
      if typ.sons.len == 0:
        return
      symbol = typ.sons[0]
    of tyAlias:
      if typ.sons.len == 0:
        return
      symbol = typ.sons[^1]
    else:
      return

proc privateNominal(evidence: GenericEvidence, symbol: string,
    visited: var HashSet[string]): string =
  # Pass the evidence explicitly so a closure does not copy the full index.
  if symbol in visited or symbol notin evidence.types:
    return
  visited.incl symbol
  let typ = evidence.types[symbol]
  if typ.kind notin {tyGenericInst, tyGenericInvocation} and
      typ.nominal.len > 0:
    if typ.nominal in evidence.publicTypes:
      return
    if typ.nominal in evidence.declarations and
        not evidence.declarations[typ.nominal].findChildTag("type0").cursorIsNil:
      return typ.nominal
  let limit = typ.sons.len - ord(typ.kind == tyGenericInst)
  for index in 0 ..< limit:
    result = evidence.privateNominal(typ.sons[index], visited)
    if result.len > 0:
      return
  # Proc descriptors can omit their sons and keep only formal AST slots.
  if typ.kind == tyProc:
    for parameter in evidence.formalSignatureTypes(typ.formals):
      result = evidence.privateNominal(parameter, visited)
      if result.len > 0:
        return

proc privateSignatureType*(evidence: GenericEvidence, declaration: Cursor): string =
  ## Finds a private nominal type callers would need to spell in a signature.
  ## Public declarations hide their storage. Generic instances expose their
  ## arguments and hide the fields of the realized body.
  var visited: HashSet[string]
  for symbol in evidence.signatureTypes(declaration):
    result = evidence.privateNominal(symbol, visited)
    if result.len > 0:
      return

proc isTypeDesc(evidence: GenericEvidence, symbol: string,
    visited: var HashSet[string]): bool =
  if symbol in visited or symbol notin evidence.types:
    return false
  visited.incl symbol
  let typ = evidence.types[symbol]
  if typ.kind == tyTypeDesc:
    return true
  if typ.sons.len == 0:
    return false
  case typ.kind
  of tyAlias, tyGenericBody:
    evidence.isTypeDesc(typ.sons[^1], visited)
  of tyGenericInst:
    # The realized body can be the operand of typedesc, so check the head too.
    evidence.isTypeDesc(typ.sons[^1], visited) or
      evidence.isTypeDesc(typ.sons[0], visited)
  of tyGenericInvocation:
    evidence.isTypeDesc(typ.sons[0], visited)
  else:
    false

proc hasTypeDescParameter*(evidence: GenericEvidence, declaration: Cursor): bool =
  ## A `typedesc` parameter exists only at compile time, so a routine with one
  ## has no C entry point that takes it.
  let types = evidence.signatureTypes(declaration)
  var visited: HashSet[string]
  for index in 1..<types.len:
    if evidence.isTypeDesc(types[index], visited):
      return true

proc overloadParameterTypesImpl(evidence: GenericEvidence, declaration: Cursor,
    sources: var seq[string], allowPrivateNominals: bool): seq[string]

template withRoutineContext(declaration: Cursor, body: untyped) =
  ## Names the routine whose signature an argument failure came from.
  try:
    body
  except GenericExportError as error:
    let routine = declaration.findChildKind(SymbolDef)
    let name = if routine.cursorIsNil: "a generic routine" else: routine.symName
    fail(error.msg & " in exported routine " & name.split('.')[0] & " (" & name & ")")

proc overloadParameterTypes*(evidence: GenericEvidence, declaration: Cursor,
    sources: var seq[string], allowPrivateNominals = false): seq[string] =
  ## Private names may be spelled for selector matching, before validation.
  withRoutineContext(declaration):
    result = evidence.overloadParameterTypesImpl(declaration, sources, allowPrivateNominals)

proc routineSignatureTypes*(evidence: GenericEvidence, declaration: Cursor,
    sources: var seq[string]): seq[string] =
  ## Spells the return and parameter types, requiring public nominal declarations.
  withRoutineContext(declaration):
    for symbol in evidence.signatureTypes(declaration):
      if symbol.len > 0:
        var visiting = initHashSet[string]()
        result.add evidence.typeExpression(symbol, sources, visiting)

proc overloadParameterTypesImpl(evidence: GenericEvidence, declaration: Cursor,
    sources: var seq[string], allowPrivateNominals: bool): seq[string] =
  let types = evidence.signatureTypes(declaration)
  if types.len == 0:
    fail("missing resolved parameter types for " & declaration.findChildKind(SymbolDef).symName)
  for index in 1..<types.len:
    var visiting = initHashSet[string]()
    result.add evidence.typeExpression(types[index], sources, visiting, allowPrivateNominals)

proc specializationArgumentsImpl(evidence: GenericEvidence, origin, instance: Cursor,
    sources: var seq[string], allowPrivateNominals: bool): seq[string]

proc specializationArguments*(evidence: GenericEvidence, origin, instance: Cursor,
    sources: var seq[string], allowPrivateNominals = false): seq[string] =
  withRoutineContext(instance):
    result = evidence.specializationArgumentsImpl(origin, instance, sources, allowPrivateNominals)

proc specializationArgumentsImpl(evidence: GenericEvidence, origin, instance: Cursor,
    sources: var seq[string], allowPrivateNominals: bool): seq[string] =
  let instance_symbol = instance.findChildKind(SymbolDef).symName
  if instance_symbol in evidence.offers:
    for argument in evidence.offers[instance_symbol]:
      var visiting = initHashSet[string]()
      result.add evidence.typeExpression(argument, sources, visiting, allowPrivateNominals)
    return
  let parameters = evidence.genericParameters(origin)
  var parameter_set = initHashSet[string]()
  for parameter in parameters: parameter_set.incl parameter
  var bindings: Table[string, string]
  let formal_types = evidence.signatureTypes(origin)
  let actual_types = evidence.signatureTypes(instance)
  if formal_types.len != actual_types.len:
    fail("compiler generic signature arity mismatch")
  for index, formal in formal_types:
    evidence.bindTypes(formal, actual_types[index], parameter_set, bindings)
  for parameter in parameters:
    if parameter notin bindings:
      fail("compiler did not preserve concrete generic argument " & parameter &
        " in " & origin.findChildKind(SymbolDef).symName & " -> " &
        instance.findChildKind(SymbolDef).symName & ": " &
        $evidence.types.getOrDefault(origin.declarationType).sons & " -> " &
        $evidence.types.getOrDefault(instance.declarationType).sons)
    var visiting = initHashSet[string]()
    result.add evidence.typeExpression(bindings[parameter], sources, visiting, allowPrivateNominals)
  if result.len == 0:
    fail("compiler did not preserve generic parameters for exported instance")

proc originDeclaration*(evidence: GenericEvidence, symbol: string): Cursor =
  evidence.declarations.getOrDefault(symbol)

proc signatureTypeKey(evidence: GenericEvidence, symbol: string): string =
  if symbol notin evidence.types: return symbol
  let typ = evidence.types[symbol]
  if typ.kind == tyAlias: return evidence.signatureTypeKey(typ.sons[^1])
  if typ.nominal.len > 0 and typ.kind notin {tyGenericInst, tyGenericInvocation}:
    return $typ.kind & ":" & typ.nominal
  result = $typ.kind
  let limit = typ.sons.len - ord(typ.kind == tyGenericInst)
  for index in 0..<limit:
    result.add "[" & evidence.signatureTypeKey(typ.sons[index]) & "]"

proc signatureKey*(evidence: GenericEvidence, declaration: Cursor): string =
  let types = evidence.signatureTypes(declaration)
  if types.len == 0:
    fail("missing compiler routine type for " & declaration.findChildKind(SymbolDef).symName)
  for index in 1..<types.len:
    result.add "\x1f" & evidence.signatureTypeKey(types[index])
