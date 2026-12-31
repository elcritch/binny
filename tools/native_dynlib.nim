import std/[algorithm, json, os, sha1, strutils]
import binny/native_dynlib
import binny/native_dynlib/exportconfig
import binny/native_dynlib/staticlib

proc usage() {.noreturn.} =
  quit """
usage:
  native_dynlib prepare NIMCACHE SOURCE_ROOT MAIN_SOURCE C_ROOT [--config:CONFIG] [--c-build-manifest:JSON] [--forbid-exceptions] [--snapshot:FILE] [--ic-c-root] [--c-lib-path:DIR] [--print-root]
  native_dynlib restore-root NIMCACHE SNAPSHOT C_ROOT
  native_dynlib exports NIMCACHE SOURCE_ROOT MAIN_SOURCE LIBRARY EXPORT_LIST [--config:CONFIG] [--forbid-exceptions]
  native_dynlib root NIMCACHE MAIN_SOURCE LIBRARY EXPORT_LIST [--config:CONFIG] [--forbid-exceptions]
  native_dynlib bindings NIMCACHE SOURCE_ROOT SOURCE LIBRARY OUTPUT [--config:CONFIG] [--library-strdefine] [--forbid-exceptions]
  native_dynlib pic NIMCACHE
  native_dynlib promote INPUT.a OUTPUT.a EXPORT_LIST
  native_dynlib link INPUT.a OUTPUT_LIBRARY EXPORT_LIST [LINKER_ARG ...]
"""

type NativeExportControl = object
  initSymbol: string
  symbols: seq[NativeExportSymbol]

proc rootDigest(cache, source: string): string =
  let inputs = readFile(cache / nativeCompilerPathsFilename)
  $secureHash(inputs & "\n" & source)

proc snapshotRoot(cache, main_source, root, path: string) =
  # The generated root imports modules directly. It can keep a removed
  # dependency alive even after the producer stops importing it.
  var modules: seq[string]
  for module in activeSemanticBifPaths(cache, main_source):
    modules.add module.extractFilename
  modules.sort()
  let source = readFile(root)
  writeFile(path, $(%*{
    "digest": rootDigest(cache, source), "modules": modules, "source": source,
  }))

proc restoreRoot(cache, path, root: string): bool =
  try:
    let snapshot = parseFile(path)
    if snapshot.kind != JObject:
      return false
    let source = snapshot.getOrDefault("source").getStr
    if source.len == 0 or snapshot.getOrDefault("digest").getStr != rootDigest(cache, source):
      return false
    writeFile(root, source)
    result = true
  except JsonParsingError, IOError:
    return false

proc loadConfigArgument(value: string): NativeExportConfig =
  for prefix in ["--config:", "--config="]:
    if value.startsWith(prefix) and value.len > prefix.len:
      return loadNativeExportConfig(value[prefix.len ..^ 1])
  quit "invalid native export config option: " & value

proc applyConfigArgument(config: var NativeExportConfig, value: string) =
  if value == "--forbid-exceptions":
    config.forbidExceptions = true
  else:
    let forbidExceptions = config.forbidExceptions
    config = loadConfigArgument(value)
    config.forbidExceptions = config.forbidExceptions or forbidExceptions

proc addExport(result: var NativeExportControl, name: string) =
  if result.initSymbol.len == 0:
    if "_NimMain_" notin name:
      quit "invalid native initializer export: " & name
    result.initSymbol = name
  else:
    result.symbols.add NativeExportSymbol(cSymbol: name)

proc readExportList(path: string): NativeExportControl =
  when defined(macosx):
    for line in path.readFile.splitLines:
      let name = line.strip
      if name.len > 0:
        if name[0] != '_':
          quit "invalid Darwin export name: " & name
        result.addExport(name[1 ..^ 1])
  elif defined(linux) or defined(freebsd):
    var inGlobalSection = false
    for line in path.readFile.splitLines:
      let value = line.strip
      if value == "global:":
        inGlobalSection = true
      elif value == "local:":
        inGlobalSection = false
      elif inGlobalSection and value.endsWith(";"):
        let name = value[0 ..< value.high].strip
        if name.len > 0:
          result.addExport(name)
  elif defined(windows):
    for line in path.readFile.splitLines:
      let value = line.strip
      if value.len > 0 and value != "EXPORTS" and not value.startsWith("LIBRARY "):
        result.addExport(value.split('=', 1)[0].strip)
  else:
    quit "native dynamic libraries are unsupported on " & hostOS
  if result.initSymbol.len == 0:
    quit "native export list has no initializer"

if paramCount() == 0:
  usage()

try:
  case paramStr(1)
  of "restore-root":
    if paramCount() != 4:
      usage()
    if not restoreRoot(paramStr(2), paramStr(3), paramStr(4)):
      quit(QuitFailure)
  of "prepare":
    if paramCount() notin 5..12:
      usage()
    var exportConfig: NativeExportConfig
    var cBuildManifest, snapshot, cLibPath: string
    var incrementalCRoot, printRoot = false
    for index in 6..paramCount():
      let argument = paramStr(index)
      if argument.startsWith("--c-build-manifest:"):
        cBuildManifest = argument["--c-build-manifest:".len ..^ 1]
      elif argument.startsWith("--snapshot:"):
        snapshot = argument["--snapshot:".len ..^ 1]
      elif argument == "--ic-c-root":
        incrementalCRoot = true
      elif argument.startsWith("--c-lib-path:"):
        cLibPath = argument["--c-lib-path:".len ..^ 1]
      elif argument == "--print-root":
        printRoot = true
      else:
        exportConfig.applyConfigArgument(argument)
    let backend = prepareNativeRoutines(
      paramStr(2), paramStr(3), paramStr(4), paramStr(5), exportConfig, cBuildManifest,
      incrementalCRoot, cLibPath,
    )
    if snapshot.len > 0 and (backend == ncbC or incrementalCRoot):
      snapshotRoot(paramStr(2), paramStr(4), paramStr(5), snapshot)
    if printRoot:
      # The one-pass C root splices this output into itself at compile time.
      stdout.write readFile(paramStr(5))
    else:
      case backend
      of ncbC:
        echo "generated C-backend roots: ", paramStr(5)
      of ncbIncremental:
        if incrementalCRoot:
          echo "generated incremental C-backend roots: ", paramStr(5)
        else:
          echo "rooted incremental C NIF definitions"
  of "exports":
    if paramCount() notin 6..8:
      usage()
    var exportConfig: NativeExportConfig
    for index in 7 .. paramCount():
      exportConfig.applyConfigArgument(paramStr(index))
    let
      mainSource = paramStr(4)
      symbols = nativeExportSymbols(paramStr(2), paramStr(3), exportConfig)
      bifPath = findSemanticBifPath(paramStr(2), mainSource)
      initSymbol = nativeInitSymbol(paramStr(5), bifPath)
    writeNativeExportList(paramStr(6), initSymbol, symbols)
    echo "NimMain -> ", initSymbol
    for symbol in symbols:
      echo symbol.nifSymbol, " -> ", symbol.cSymbol
  of "root":
    if paramCount() notin 5..7:
      usage()
    let mainSource = paramStr(3)
    let
      exportConfig = block:
        var value: NativeExportConfig
        for index in 6 .. paramCount():
          value.applyConfigArgument(paramStr(index))
        value
      symbols =
        rootPublicRoutines(paramStr(2), mainSource.parentDir, mainSource, exportConfig)
      bifPath = findSemanticBifPath(paramStr(2), mainSource)
      initSymbol = nativeInitSymbol(paramStr(4), bifPath)
    writeNativeExportList(paramStr(5), initSymbol, symbols)
    echo "NimMain -> ", initSymbol
    for symbol in symbols:
      echo symbol.nifSymbol, " -> ", symbol.cSymbol
  of "bindings":
    if paramCount() notin 6 .. 9:
      usage()
    var
      exportConfig: NativeExportConfig
      libraryNameStrdefine = false
    for index in 7 .. paramCount():
      let argument = paramStr(index)
      if argument == "--library-strdefine":
        libraryNameStrdefine = true
      else:
        exportConfig.applyConfigArgument(argument)
    let config = initBifNativeBindingsConfig(
      paramStr(4),
      paramStr(2),
      paramStr(5),
      paramStr(3),
      exportConfig,
      libraryNameStrdefine,
    )
    discard config.writeNativeBindings(paramStr(6))
  of "pic":
    if paramCount() != 2:
      usage()
    when defined(linux) or defined(freebsd):
      compileElfPicObjects(paramStr(2))
    else:
      quit "PIC object recompilation is only needed on ELF platforms"
  of "promote":
    if paramCount() != 4:
      usage()
    let control = readExportList(paramStr(4))
    promoteNativeArchive(paramStr(2), paramStr(3), control.symbols)
  of "link":
    if paramCount() < 4:
      usage()
    let control = readExportList(paramStr(4))
    var linkerArgs: seq[string]
    for index in 5 .. paramCount():
      linkerArgs.add paramStr(index)
    linkNativeDynlib(
      paramStr(2), paramStr(3), paramStr(4), control.initSymbol, linkerArgs = linkerArgs
    )
  else:
    usage()
except NativeStaticLibError as error:
  quit error.msg
except NativeExportConfigError as error:
  quit error.msg
