## Generates Nimony bindings for a selected API compiled as a Nim 2 shared library.

import ./nimversion
import std/[macros, os, sequtils, sets, strutils, tables]

type
  WireKind = enum
    wkScalar, wkBool, wkDistinct, wkHandle

  WireType = object
    kind: WireKind
    producer: NimNode
    client, wire: string

proc storeHandle[T](value: sink T): pointer =
  when T is ref:
    if system.isNil(value):
      raise newException(ValueError, "Nim 2 returned a nil handle")
  let storage = create(T)
  storage[] = move value
  storage

proc destroyHandle[T](handle: pointer) {.raises: [].} =
  if handle != nil:
    let storage = cast[ptr T](handle)
    `=destroy`(storage[])
    dealloc(storage)

proc checkedHandle[T](handle: pointer): ptr T =
  if handle == nil:
    raise newException(ValueError, "empty Binny handle")
  result = cast[ptr T](handle)
  when T is ref:
    if system.isNil(result[]):
      raise newException(ValueError, "empty Nim 2 reference in Binny handle")

proc copyError(message: string): cstring {.raises: [].} =
  result = cast[cstring](allocShared0(message.len + 1))
  if message.len != 0:
    copyMem(result, unsafeAddr message[0], message.len)

func isCIdentifier(name: string): bool =
  name.len > 0 and name[0] notin Digits and name.allIt(it in IdentChars)

proc registerType(types: var OrderedTable[string, WireType]; typ: WireType) =
  if not typ.client.isCIdentifier:
    error("Nimony binding type names must be C identifiers", typ.producer)
  let key = typ.client.normalize
  if key.startsWith("binny"):
    error("type names starting with Binny are reserved in generated bindings", typ.producer)
  if key in types and not types[key].producer.sameType(typ.producer):
    error("multiple Nimony binding types named " & typ.client, typ.producer)
  types[key] = typ

proc abiType(typ: NimNode; types: var OrderedTable[string,
    WireType]): WireType =
  result.producer = typ
  case typ.typeKind
  of ntyInt, ntyInt8, ntyInt16, ntyInt32, ntyInt64,
      ntyUInt, ntyUInt8, ntyUInt16, ntyUInt32, ntyUInt64, ntyFloat32, ntyFloat64:
    result.client = ($typ.typeKind)[3 .. ^1].toLowerAscii
    result.wire = result.client
  of ntyFloat:
    result.client = "float64"
    result.wire = result.client
  of ntyBool:
    result.kind = wkBool
    result.client = "bool"
    result.wire = "uint8"
  of ntyDistinct:
    let base = typ.getTypeImpl[0]
    let base_wire = abiType(base, types)
    if base_wire.kind != wkScalar:
      error("Nimony bindings require a numeric base for distinct types", typ)
    result.kind = wkDistinct
    result.client = typ.strVal
    result.wire = base_wire.wire
    types.registerType(result)
  of ntyObject, ntyRef:
    if typ.kind != nnkSym:
      error("Nimony handles require a named Nim 2 type", typ)
    result.kind = wkHandle
    result.client = typ.strVal
    result.wire = "pointer"
    types.registerType(result)
  else:
    error("unsupported Nimony binding type: " & typ.repr, typ)

proc exportC(name: string; arguments: openArray[NimNode];
    body: NimNode): NimNode =
  newProc(genSym(nskProc, name), arguments, body, pragmas = nnkPragma.newTree(
    ident("cdecl"), ident("dynlib"), newColonExpr(ident("exportc"), newLit(name)),
    newColonExpr(ident("raises"), newNimNode(nnkBracket))
  ))

proc fromWire(typ: WireType; arg: NimNode): NimNode =
  case typ.kind
  of wkScalar, wkDistinct:
    newCall(typ.producer, arg)
  of wkBool:
    newCall(bindSym"bool", arg)
  of wkHandle:
    newCall(nnkBracketExpr.newTree(bindSym"checkedHandle", typ.producer), arg)

proc toWire(typ: WireType; value: NimNode): NimNode =
  case typ.kind
  of wkScalar, wkDistinct, wkBool:
    newCall(ident(typ.wire), value)
  of wkHandle:
    newCall(nnkBracketExpr.newTree(bindSym"storeHandle", typ.producer), value)

proc quoted(name: string): string =
  "`" & name & "`"

macro generateNimonyBindings*(
    output, library, prefix: static[string]; routines: varargs[typed]
): untyped =
  ## Wrap named procedures and functions in a C ABI and write their Nimony module.
  ## The library name is the path used by Nimony's dynamic loader.
  if not prefix.isCIdentifier:
    error("Nimony binding prefix must be a C identifier")
  if routines.len == 0:
    error("select at least one routine for the Nimony bindings")

  result = newStmtList()
  var
    types: OrderedTable[string, WireType]
    names: HashSet[string]
    declarations, wrappers: string
  for routine in routines:
    if routine.kind != nnkSym or routine.symKind notin {nskProc, nskFunc}:
      error("select an unambiguous Nim 2 proc or func for the Nimony bindings", routine)
    let name = routine.strVal
    if not name.isCIdentifier:
      error("Nimony binding routine names must be C identifiers", routine)
    if name.normalize.startsWith("binny"):
      error("routine names starting with Binny are reserved in generated bindings", routine)
    if name.normalize in names:
      error("duplicate Nimony binding routine: " & name, routine)
    names.incl(name.normalize)

    let
      formal = routine.getTypeInst[0]
      has_result = formal[0].kind != nnkEmpty and formal[0].typeKind != ntyVoid
      c_symbol = prefix & "_" & name & "_" & routine.signatureHash
      raw = "binnyCall" & $names.len
      call = newCall(routine)
      body = newStmtList()
    var
      signature = @[bindSym"cstring"]
      foreign_params, client_params, passed: seq[string]
      returns: WireType
    for group in formal[1 .. ^1]:
      let
        param_type = group[^2]
        mutable = param_type.kind == nnkVarTy
        typ = abiType(if mutable: param_type[0] else: param_type, types)
      if mutable and typ.kind != wkHandle:
        error("only opaque handles support var parameters in Nimony bindings", param_type)
      for param in group[0 ..< group.len - 2]:
        if param.strVal.normalize.startsWith("binny"):
          error("parameter names starting with Binny are reserved in generated bindings", param)
        let
          public_name = quoted(param.strVal)
          local_name = "arg" & $passed.len
          abi_arg = genSym(nskParam, local_name)
        foreign_params.add local_name & ": " & (if typ.kind ==
            wkHandle: "nil pointer" else: typ.wire)
        client_params.add public_name & ": " & quoted(typ.client)
        signature.add newIdentDefs(abi_arg, ident(typ.wire))
        let expression = typ.fromWire(abi_arg)
        if typ.kind == wkHandle:
          passed.add public_name & ".binnyHandle"
          call.add newTree(nnkBracketExpr, expression)
        else:
          passed.add (
            if typ.kind in {wkBool, wkDistinct}: typ.wire & "(" & public_name & ")"
            else: public_name
          )
          call.add expression
    if has_result:
      returns = abiType(formal[0], types)
      let out_arg = genSym(nskParam, "output")
      signature.add newIdentDefs(out_arg, nnkPtrTy.newTree(ident(returns.wire)))
      foreign_params.add "output: ptr " & (if returns.kind ==
          wkHandle: "(nil pointer)" else: returns.wire)
      if returns.kind == wkHandle:
        passed.add "addr result.binnyHandle"
      else:
        passed.add "addr binnyValue"
      body.add newAssignment(nnkBracketExpr.newTree(out_arg), returns.toWire(call))
    else:
      body.add call

    let raw_params = foreign_params.join("; ")
    declarations.add "proc " & raw & "(" & raw_params & "): nil cstring {." &
      "cdecl, importc: " & c_symbol.escape & ", dynlib: binnyLibrary.}\n"
    wrappers.add "\nproc " & quoted(name) & "*(" & client_params.join("; ") & ")"
    if has_result:
      wrappers.add ": " & quoted(returns.client)
    wrappers.add " {.raises: ref BinnyError.} =\n"
    if has_result:
      if returns.kind == wkHandle:
        wrappers.add "  result = " & quoted(returns.client) & "(binnyHandle: nil)\n"
      else:
        wrappers.add "  var binnyValue = default(" & returns.wire & ")\n"
    wrappers.add "  binnyCheckError(" & raw & "(" & passed.join(", ") & "))\n"
    if has_result and returns.kind != wkHandle:
      wrappers.add "  result = "
      wrappers.add:
        case returns.kind
        of wkBool: "binnyValue != 0"
        of wkDistinct: quoted(returns.client) & "(binnyValue)"
        else: "binnyValue"
      wrappers.add "\n"

    let guarded = quote do:
      try:
        `body`
      except Exception as exc:
        return copyError(exc.msg)
    result.add exportC(c_symbol, signature, guarded)

  let error_free = prefix & "_freeError"
  let error_message = genSym(nskParam, "message")
  let release_error = quote do:
    deallocShared(`error_message`)
  result.add exportC(error_free, @[newEmptyNode(), newIdentDefs(error_message,
      bindSym"cstring")],
    release_error)

  var source = "# Generated by Binny.\n\nconst binnyLibrary = " &
      library.escape &
    "\n\ntype BinnyError* = object of Exception\n\n" &
    "proc binnyFreeError(message: nil cstring) {.cdecl, importc: " &
        error_free.escape &
    ", dynlib: binnyLibrary.}\n\n" &
    "proc binnyCheckError(message: nil cstring) {.raises: ref BinnyError.} =\n" &
    "  if message != nil:\n" &
    "    let text = fromCString(message)\n" &
    "    binnyFreeError(message)\n" &
    "    raise newException(BinnyError, text)\n"

  for _, typ in types:
    if typ.client.normalize in names:
      error("Nimony binding routine and type share the name " & typ.client, typ.producer)
    let name = quoted(typ.client)
    if typ.kind == wkDistinct:
      source.add "\ntype " & name & "* = distinct " & typ.wire & "\n"
      continue
    let
      release = prefix & "_destroy_" & typ.client & "_" &
          typ.producer.signatureHash
      raw = "binnyDestroy" & typ.client
      handle = genSym(nskParam, "handle")
      destroy_call = newCall(nnkBracketExpr.newTree(bindSym"destroyHandle",
          typ.producer), handle)
    result.add exportC(release, @[newEmptyNode(), newIdentDefs(handle,
        bindSym"pointer")],
      newStmtList(destroy_call))
    source.add "\ntype " & name & "* = object\n" &
      "  binnyHandle: nil pointer\n\n" &
      "proc " & raw & "(handle: nil pointer) {.cdecl, importc: " &
          release.escape &
      ", dynlib: binnyLibrary.}\n\n" &
      "proc `=destroy`*(value: " & name & ") {.sideEffect.} =\n" &
      "  if value.binnyHandle != nil:\n" &
      "    " & raw & "(value.binnyHandle)\n\n" &
      "proc `=wasMoved`*(value: var " & name & ") = value.binnyHandle = nil\n" &
      "proc `=copy`*(dest: var " & name & "; src: " & name & ") {.error.}\n" &
      "proc `=dup`*(src: " & name & "): " & name & " {.error.}\n"

  source.add "\n" & declarations & wrappers
  let output_dir = output.parentDir
  if output_dir.len > 0 and not dirExists(output_dir):
    error("create the Nimony binding output directory first: " & output_dir)
  if not fileExists(output) or readFile(output) != source:
    writeFile(output, source)
