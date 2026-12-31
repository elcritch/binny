## Reusable NimScript orchestration for BIF-derived native dynamic libraries.
##
## Import this module from ``config.nims``. Projects provide their producer,
## export configuration, compiler arguments, and any platform linker arguments;
## Binny owns the two compiler passes, archive construction, symbol promotion,
## filtered dynamic-library link, and binding generation.

when not defined(nimscript):
  {.error: "binny/native_dynlib/build is intended for config.nims".}

import ../nimversion
import std/[algorithm, json, os, strutils, tables]
import cachepaths

type
  NativeDynlibBuildError* = object of CatchableError

  NativeDynlibBuildConfig* = object
    ## User-controlled inputs for one native dynamic-library build.
    sourcePath*: string
    sourceRoot*: string
    buildRoot*: string
    libraryName*: string
    bindingsPath*: string
    exportConfigPath*: string
    compiler*: string
    backend*: string
    nimArgs*: seq[string]
    linkerArgs*: seq[string]
    libraryNameStrdefine*: bool
    ## Reject raising exports. Defaults to the
    ## ``features.binny.forbidExceptions`` compile-time feature.
    forbidExceptions*: bool
    ## Incremental builds: try the last verified C root first, then validate it
    ## against fresh BIF. C builds always prepare the root in their single pass.
    reusePreparedRoot*: bool

const
  binnyProjectDir = currentSourcePath.parentDir.parentDir.parentDir
  nativeCompilerPathsFilename = "binny_nim_paths.json"
  preparedRootFilename = "binny_prepared.json"

proc fail(message: string) {.noreturn.} =
  raise newException(NativeDynlibBuildError, message)

func nativeLibrarySuffix(): string =
  case hostOS
  of "macosx": ".dylib"
  of "linux", "freebsd": ".so"
  of "windows": ".dll"
  else: ""

proc absoluteProjectPath(path: string): string =
  if path.isAbsolute():
    result = path
  else:
    result = absolutePath(path)
  normalizePath(result)

proc initNativeDynlibBuildConfig*(
    sourcePath, libraryName: string,
    buildRoot = ".nimcache/native_dynlib",
    sourceRoot = "",
    bindingsPath = "",
    exportConfigPath = "",
    backend = "",
    compiler = "",
    forbidExceptions = defined(features.binny.forbidExceptions),
    reusePreparedRoot = false,
): NativeDynlibBuildConfig =
  ## Creates a native-dynlib build with normal ``nim c`` as the default backend.
  ##
  ## ``buildRoot`` receives a backend-specific subdirectory. A bare
  ## ``libraryName`` receives the platform dynamic-library suffix.
  result.sourcePath =
    if sourcePath.len > 0:
      absoluteProjectPath(sourcePath)
    else:
      ""
  result.sourceRoot =
    if sourceRoot.len > 0:
      absoluteProjectPath(sourceRoot)
    elif result.sourcePath.parentDir.len > 0:
      result.sourcePath.parentDir
    else:
      absoluteProjectPath(".")
  result.buildRoot = absoluteProjectPath(buildRoot)
  result.libraryName =
    if libraryName.len == 0:
      ""
    elif libraryName.splitFile.ext.len == 0:
      libraryName & nativeLibrarySuffix()
    else:
      libraryName
  result.bindingsPath =
    if bindingsPath.len > 0:
      absoluteProjectPath(bindingsPath)
    else:
      ""
  result.exportConfigPath =
    if exportConfigPath.len > 0:
      absoluteProjectPath(exportConfigPath)
    else:
      ""
  result.backend =
    if backend.len > 0:
      backend.strip().toLowerAscii()
    else:
      "c"
  result.compiler =
    if compiler.len > 0:
      compiler
    else:
      getCurrentCompilerExe()
  result.forbidExceptions = forbidExceptions
  result.reusePreparedRoot = reusePreparedRoot

func nativeBuildDir*(config: NativeDynlibBuildConfig): string =
  ## Returns the backend-specific artifact directory.
  config.buildRoot / config.backend

func nativeLibraryPath*(config: NativeDynlibBuildConfig): string =
  ## Returns the generated dynamic-library path.
  config.nativeBuildDir / config.libraryName

func nativePrivateArchivePath*(config: NativeDynlibBuildConfig): string =
  ## Returns the unpromoted archive path, primarily for diagnostics and tests.
  let stem = config.libraryName.splitFile.name
  config.nativeBuildDir / (stem & ".private.a")

func nativePublicArchivePath*(config: NativeDynlibBuildConfig): string =
  ## Returns the archive containing promoted API symbols.
  config.nativeBuildDir / (config.libraryName.splitFile.name & ".a")

func nativeExportListPath*(config: NativeDynlibBuildConfig): string =
  ## Returns the platform linker export-control path.
  config.nativeBuildDir / (config.libraryName.splitFile.name & ".exports")

func quoteShellCommand(arguments: openArray[string]): string =
  for index, argument in arguments:
    if index > 0:
      result.add ' '
    result.add argument.quoteShell()

proc runCommand(arguments: openArray[string]) =
  exec quoteShellCommand(arguments)

proc captureCommand(arguments: openArray[string]): tuple[output: string, exitCode: int] =
  # gorgeEx runs in the script's directory, but `nim ic` names generated C
  # files relative to the working directory. Match the directory exec uses.
  when defined(windows):
    gorgeEx(quoteShellCommand(arguments))
  else:
    gorgeEx("cd " & getCurrentDir().quoteShell & " && " & quoteShellCommand(arguments))

proc runNim(config: NativeDynlibBuildConfig, arguments: openArray[string]) =
  var command = @[config.compiler]
  command.add arguments
  runCommand(command)

proc validate(config: NativeDynlibBuildConfig) =
  if config.backend notin ["c", "ic"]:
    fail("native dynlib backend must be either 'c' or 'ic'")
  if config.sourcePath.len == 0:
    fail("native dynlib source path cannot be empty")
  if not fileExists(config.sourcePath):
    fail("native dynlib source is missing: " & config.sourcePath)
  if config.libraryName.len == 0:
    fail("native dynlib library name cannot be empty")
  if config.exportConfigPath.len > 0 and not fileExists(config.exportConfigPath):
    fail("native dynlib export config is missing: " & config.exportConfigPath)
  if nativeLibrarySuffix().len == 0:
    fail("native dynamic libraries are unsupported on " & hostOS)

func producerCache(config: NativeDynlibBuildConfig): string =
  config.nativeBuildDir / "producer"

proc captureCompilerSearchPaths(config: NativeDynlibBuildConfig) =
  var command = @[
    config.compiler, "dump", "--dump.format:json",
  ]
  command.add config.nimArgs
  command.add ["--hints:off", "--warnings:off", config.sourcePath]
  let (output, exitCode) = gorgeEx(quoteShellCommand(command))
  if exitCode != 0:
    fail("nim dump failed while resolving native dependency paths:\n" & output)
  let description =
    try:
      parseJson(output)
    except JsonParsingError:
      fail("nim dump returned invalid JSON while resolving native dependency paths")
  if description.kind != JObject or not description.hasKey("lib_paths") or
      description["lib_paths"].kind != JArray:
    fail("nim dump JSON has no lib_paths array")

  var searchPaths: seq[string]
  for node in description["lib_paths"]:
    if node.kind != JString:
      fail("nim dump JSON contains a non-string lib_paths entry")
    let value = node.getStr
    if value.len == 0:
      continue
    let path = absoluteProjectPath(value)
    if dirExists(path) and path notin searchPaths:
      searchPaths.add path
  let manifest = %*{"lib_paths": searchPaths}
  if config.reusePreparedRoot:
    let exports =
      if config.exportConfigPath.len > 0: readFile(config.exportConfigPath)
      else: ""
    manifest["rootInputs"] = %*{
      "source": config.sourcePath, "sourceRoot": config.sourceRoot,
      "cache": config.producerCache, "compiler": config.compiler,
      "version": description.getOrDefault("version"),
      "nimExe": description.getOrDefault("nimExe"),
      "defines": description.getOrDefault("defined_symbols"),
      "os": hostOS, "cpu": hostCPU, "args": config.nimArgs,
      "exportConfig": config.exportConfigPath, "exports": exports,
      "forbidExceptions": config.forbidExceptions,
    }
  writeFile(config.producerCache / nativeCompilerPathsFilename, $manifest)

func toolCache(config: NativeDynlibBuildConfig): string =
  config.nativeBuildDir / "tool"

func toolBinary(config: NativeDynlibBuildConfig): string =
  config.toolCache / "native_dynlib"

func backendOutput(config: NativeDynlibBuildConfig): string =
  config.producerCache / "native_backend"

func cRootSource(config: NativeDynlibBuildConfig): string =
  config.producerCache / "binny_native_root.nim"

func cRootBodySource(config: NativeDynlibBuildConfig): string =
  config.producerCache / "binny_native_root_body.nim"

func toolSource(): string =
  binnyProjectDir / "tools/native_dynlib.nim"

proc producerCommand(
    config: NativeDynlibBuildConfig, sourcePath: string, extra_args: openArray[string] = []
): seq[string] =
  var arguments = @[config.compiler, config.backend]
  arguments.add config.nimArgs
  arguments.add [
    "--genBif:on",
    "-d:binnyNativeDynlibProducer",
    "--app:staticlib",
    "--nimcache:" & config.producerCache,
    "--out:" & config.backendOutput,
  ]
  arguments.add extra_args
  if hostOS in ["linux", "freebsd"]:
    arguments.add "--passC:-fPIC"
  arguments.add sourcePath
  result = arguments

# Reuse the tool when building and staging in the same NimScript session.
var builtTools: Table[string, string]

proc buildTool(config: NativeDynlibBuildConfig) =
  if not fileExists(toolSource()):
    fail("Binny native dynlib tool is missing: " & toolSource())
  let binary = config.toolBinary
  if binary in builtTools and builtTools[binary] == config.compiler and fileExists(binary):
    return
  builtTools.del(binary)
  var arguments =
    @[
      "c",
      "-d:release",
      # Let Nim check the helper's dependencies and compiler across invocations.
      "-d:nimBetterRun",
      "--hints:off",
      "--path:" & binnyProjectDir,
      "--nimcache:" & config.toolCache,
      "--out:" & binary,
    ]
  arguments.add toolSource()
  config.runNim(arguments)
  builtTools[binary] = config.compiler

proc toolArguments(config: NativeDynlibBuildConfig, command: string): seq[string] =
  result = @[config.toolBinary, command]

proc addExportConfig(arguments: var seq[string], config: NativeDynlibBuildConfig) =
  if config.exportConfigPath.len > 0:
    arguments.add "--config:" & config.exportConfigPath
  if config.forbidExceptions:
    arguments.add "--forbid-exceptions"

proc prepareCommand(config: NativeDynlibBuildConfig): seq[string] =
  var arguments = config.toolArguments("prepare")
  arguments.add [
    config.producerCache, config.sourceRoot, config.sourcePath, config.cRootSource
  ]
  arguments.addExportConfig(config)
  if config.backend == "c":
    arguments.add "--c-build-manifest:" & config.backendOutput & ".json"
  else:
    arguments.add "--ic-c-root"
  if config.reusePreparedRoot:
    arguments.add "--snapshot:" & config.producerCache / preparedRootFilename
  result = arguments

proc writeOnePassRoot(config: NativeDynlibBuildConfig) =
  # `--genBif` writes each module's BIF when the module closes, so the
  # producer's BIF exist once the import below finishes. The macro then asks
  # the tool for the root and splices it in: one compiler pass for C builds.
  var prepare = config.toolArguments("prepare")
  prepare.add [
    config.producerCache, config.sourceRoot, config.sourcePath, config.cRootBodySource
  ]
  prepare.addExportConfig(config)
  prepare.add ["--c-build-manifest:" & config.backendOutput & ".json", "--print-root"]
  let root = """## Generated by Binny to keep public native routines reachable.

import std/[compilesettings, macros, os]
import $1

macro binnyNativeRoot(): untyped =
  let (output, code) = gorgeEx($2 & " " &
    quoteShell("--c-lib-path:" & querySetting(libPath)))
  if code != 0:
    error("Binny could not prepare the native root:\n" & output)
  result = parseStmt(output)

binnyNativeRoot()
""" % [config.sourcePath.escape, quoteShellCommand(prepare).escape]
  if not fileExists(config.cRootSource) or readFile(config.cRootSource) != root:
    writeFile(config.cRootSource, root)

proc writeExportList(config: NativeDynlibBuildConfig) =
  var arguments = config.toolArguments("exports")
  arguments.add [
    config.producerCache, config.sourceRoot, config.sourcePath,
    config.nativeLibraryPath, config.nativeExportListPath,
  ]
  arguments.addExportConfig(config)
  runCommand(arguments)

proc producerObjects(config: NativeDynlibBuildConfig): seq[string] =
  if config.backend == "c":
    let descriptionPath = config.backendOutput & ".json"
    if not fileExists(descriptionPath):
      fail("Nim C build description is missing: " & descriptionPath)
    let description = parseJson(readFile(descriptionPath))
    if not description.hasKey("link"):
      fail("Nim C build description has no link object list: " & descriptionPath)
    for node in description["link"]:
      let path = node.getStr()
      if path.endsWith(".o") and path notin result:
        result.add path
  else:
    for path in listFiles(incrementalBackendDir(config.producerCache)):
      let supersededMain = fileExists(config.cRootSource) and
        path.extractFilename == "@m" & config.sourcePath.extractFilename & ".c.o"
      if path.endsWith(".o") and not supersededMain:
        result.add path
  result.sort()
  if result.len == 0:
    fail("native dynlib producer emitted no object files")

proc archiveObjects(config: NativeDynlibBuildConfig) =
  let archive = config.nativePrivateArchivePath
  if fileExists(archive):
    rmFile(archive)
  if config.backend == "ic" and fileExists(config.backendOutput):
    # The incremental static library lists exactly the objects of this
    # program, including those from `{.compile.}` pragmas.
    cpFile(config.backendOutput, archive)
    return
  var command =
    case hostOS
    of "macosx":
      @["/usr/bin/libtool", "-static", "-o", archive]
    of "linux", "freebsd", "windows":
      @["ar", "-rcs", archive]
    else:
      @[]
  command.add config.producerObjects()
  runCommand(command)

proc promoteAndLink(config: NativeDynlibBuildConfig) =
  runCommand(
    config.toolArguments("promote") &
      @[
        config.nativePrivateArchivePath, config.nativePublicArchivePath,
        config.nativeExportListPath,
      ]
  )
  var arguments = config.toolArguments("link")
  arguments.add [
    config.nativePublicArchivePath, config.nativeLibraryPath,
    config.nativeExportListPath,
  ]
  arguments.add config.linkerArgs
  runCommand(arguments)

proc expectedExports(config: NativeDynlibBuildConfig): seq[string] =
  var inGlobalSection = false
  for line in readFile(config.nativeExportListPath).splitLines():
    let value = line.strip()
    case hostOS
    of "macosx":
      if value.len > 0:
        result.add value
    of "linux", "freebsd":
      if value == "global:":
        inGlobalSection = true
      elif value == "local:":
        inGlobalSection = false
      elif inGlobalSection and value.endsWith(";"):
        let name = value[0 ..< value.high].strip()
        if name.len > 0:
          result.add name
    of "windows":
      if value.len > 0 and value notin ["EXPORTS"] and not value.startsWith("LIBRARY "):
        result.add value.split('=', 1)[0].strip()
    else:
      discard

proc verifyExports(config: NativeDynlibBuildConfig) =
  let command =
    case hostOS
    of "macosx":
      @["/usr/bin/nm", "-gU", config.nativeLibraryPath]
    of "linux", "freebsd":
      @["nm", "-D", "--defined-only", config.nativeLibraryPath]
    of "windows":
      @["objdump", "-p", config.nativeLibraryPath]
    else:
      @[]
  let (output, exitCode) = gorgeEx(quoteShellCommand(command))
  if exitCode != 0:
    fail("nm failed for the generated native library:\n" & output)
  var actual: seq[string]
  when defined(windows):
    var inExportNames = false
    for line in output.splitLines():
      let value = line.strip()
      if value.startsWith("[Ordinal/Name Pointer] Table"):
        inExportNames = true
      elif inExportNames:
        if value.len == 0:
          break
        let fields = value.splitWhitespace()
        if value.startsWith("[") and fields.len > 0:
          actual.add fields[^1]
  else:
    for line in output.splitLines():
      let fields = line.splitWhitespace()
      if fields.len > 0:
        actual.add fields[^1]
  actual.sort()
  var expected = config.expectedExports()
  expected.sort()
  if actual != expected:
    fail("native library exports do not match the BIF-derived export list")

proc clearSemanticFiles(config: NativeDynlibBuildConfig) =
  # Binny scans all semantic modules. Keep reusable C objects, but never let
  # a previous import graph contribute declarations to this preparation.
  for path in listFiles(config.producerCache):
    if path.endsWith(".s.bif"):
      rmFile(path)

proc tryPreparedRoot(config: NativeDynlibBuildConfig, snapshot: string): bool =
  if not fileExists(snapshot):
    return false
  let restore = config.toolArguments("restore-root") &
    @[config.producerCache, snapshot, config.cRootSource]
  if captureCommand(restore).exitCode != 0:
    return false

  # A removed or renamed routine may make the old root uncompilable. Let
  # the normal producer build report diagnostics if the source itself fails.
  config.clearSemanticFiles()
  let (output, code) = captureCommand(config.producerCommand(config.cRootSource))
  if code != 0 or captureCommand(config.prepareCommand()).exitCode != 0:
    return false
  if readFile(snapshot) != readFile(config.producerCache / preparedRootFilename):
    return false
  if output.len > 0:
    echo output
  echo "Binny reused the prepared C root"
  result = true

proc buildCProducer(config: NativeDynlibBuildConfig) =
  mkDir(config.producerCache)
  config.captureCompilerSearchPaths()
  config.clearSemanticFiles()
  config.writeOnePassRoot()
  # Binny archives the objects from the final manifest itself.
  runCommand(config.producerCommand(config.cRootSource, ["--noLinking"]))

func hasIncrementalCache(config: NativeDynlibBuildConfig): bool =
  # `nim ic` empties a nimcache that lacks its format stamp, which would remove
  # a restored root and the recorded compiler paths.
  fileExists(config.producerCache / "ic.version")

proc buildIncrementalProducer(config: NativeDynlibBuildConfig, snapshot: string) =
  # Both passes share IC's semantic cache, so unchanged modules are neither
  # checked nor compiled again.
  if config.reusePreparedRoot and config.hasIncrementalCache:
    config.captureCompilerSearchPaths()
    if config.tryPreparedRoot(snapshot):
      return
    echo "Binny preparing the C root from the producer"
  runCommand(config.producerCommand(config.sourcePath))
  if not fileExists(config.producerCache / nativeCompilerPathsFilename) or
      not config.reusePreparedRoot:
    config.captureCompilerSearchPaths()
  runCommand(config.prepareCommand())
  runCommand(config.producerCommand(config.cRootSource))

proc buildNativeDynlib*(config: NativeDynlibBuildConfig) =
  ## Builds, promotes, links, and verifies one BIF-derived native dynlib.
  config.validate()
  mkDir(config.nativeBuildDir)
  config.buildTool()
  let snapshot = config.nativeBuildDir / preparedRootFilename
  if config.backend == "c":
    config.buildCProducer()
  else:
    config.buildIncrementalProducer(snapshot)
  config.writeExportList()
  config.archiveObjects()
  config.promoteAndLink()
  config.verifyExports()
  if config.reusePreparedRoot and config.backend == "ic":
    mvFile(config.producerCache / preparedRootFilename, snapshot)

proc generateNativeDynlibBindings*(
    config: NativeDynlibBuildConfig, outputPath = "", libraryPath = ""
) =
  ## Generates bindings for a completed native dynlib.
  config.validate()
  let
    output = if outputPath.len > 0: outputPath else: config.bindingsPath
    library = if libraryPath.len > 0: libraryPath else: config.nativeLibraryPath
  if output.len == 0:
    fail("native dynlib bindings path cannot be empty")
  config.buildTool()
  if not fileExists(config.producerCache / nativeCompilerPathsFilename):
    config.captureCompilerSearchPaths()
  var arguments = config.toolArguments("bindings")
  arguments.add [
    config.producerCache, config.sourceRoot, config.sourcePath, library, output
  ]
  arguments.addExportConfig(config)
  if config.libraryNameStrdefine:
    arguments.add "--library-strdefine"
  runCommand(arguments)

proc buildNativeDynlibAndBindings*(config: NativeDynlibBuildConfig) =
  ## Builds the native dynlib and generates its consumer binding module.
  config.buildNativeDynlib()
  config.generateNativeDynlibBindings()

proc stageNativeDynlib*(config: NativeDynlibBuildConfig, outputDir: string) =
  ## Copies a completed library and generates matching bindings in ``outputDir``.
  config.validate()
  if config.bindingsPath.len == 0:
    fail("native dynlib bindings path cannot be empty when staging")
  let absoluteOutputDir = absoluteProjectPath(outputDir)
  mkDir(absoluteOutputDir)
  let
    stagedLibrary = absoluteOutputDir / config.libraryName
    stagedBindings = absoluteOutputDir / config.bindingsPath.extractFilename
    loaderPath = outputDir / config.libraryName
  cpFile(config.nativeLibraryPath, stagedLibrary)
  config.generateNativeDynlibBindings(stagedBindings, loaderPath)
