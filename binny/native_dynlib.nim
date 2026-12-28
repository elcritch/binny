## Generates native Nim dynamic-library bindings from compiler BIF and C artifacts.
##
## The required NIF/BIF reader support is vendored in ``native_dynlib/nif``.

import ./nimversion
import std/[os, sequtils, syncio]
import native_dynlib/[artifacts, bifreader, exportconfig, moduleheaders, standins]

export exportconfig

type NativeBindingsConfig* = object
  ## Paths and loader settings used to generate one binding module.
  sourcePath*: string
  nimcacheDir*: string
  libraryName*: string
  sourceRoot*: string
  exportConfig*: NativeExportConfig
  libraryNameStrdefine*: bool

func nativeLibrarySuffix(): string =
  when defined(windows):
    ".dll"
  elif defined(macosx):
    ".dylib"
  else:
    ".so"

proc initBifNativeBindingsConfig*(
    sourcePath, nimcacheDir, libraryName: string,
    sourceRoot = "",
    exportConfig = NativeExportConfig(),
    libraryNameStrdefine = false,
): NativeBindingsConfig =
  ## Creates configuration for bindings reconstructed from compiler artifacts.
  ## A bare ``libraryName`` receives the host dynamic-library suffix.
  result.sourcePath = sourcePath
  result.nimcacheDir = nimcacheDir
  result.exportConfig = exportConfig
  when defined(features.binny.forbidExceptions):
    result.exportConfig.forbidExceptions = true
  result.exportConfig.validateNativeExportConfig()
  result.libraryNameStrdefine = libraryNameStrdefine
  result.libraryName =
    if libraryName.splitFile.ext.len == 0:
      libraryName & nativeLibrarySuffix()
    else:
      libraryName
  if sourceRoot.len > 0:
    result.sourceRoot = sourceRoot
  else:
    result.sourceRoot = sourcePath.parentDir
    if result.sourceRoot.len == 0:
      result.sourceRoot = "."

proc generateNativeBindings*(config: NativeBindingsConfig): string =
  ## Returns a Nim module for BIF-derived native exports.
  ##
  ## ``nimcacheDir`` must contain matching semantic BIF and C backend artifacts.
  ## ``sourcePath`` identifies the root Nim module.
  let (api, projections) = readBifNativeBindings(
    config.nimcacheDir, config.sourceRoot, config.sourcePath, config.libraryName,
    config.exportConfig,
  )
  if api.types.anyIt(it.standIn):
    raise newException(NativeArtifactError,
      "stand-in declarations are written beside the bindings; use writeNativeBindings")
  result = generateNativeModule(api, libraryNameStrdefine = config.libraryNameStrdefine)
  if config.exportConfig.bindingModules.len == 0:
    for projection in projections:
      if projection.owners.len == 0:
        raise newException(NativeArtifactError,
          "writeNativeBindings is required for private declaration prerequisites")
      for (symbol, qualifier, fallbackImport) in projection.declaration.routines:
        var available = false
        for routine in api.procs:
          if symbol == routine.nifSymbol or symbol == routine.genericOrigin:
            available = true
            break
        if not available:
          if fallbackImport.len == 0:
            raise newException(NativeArtifactError, "cannot project native template " &
              projection.declaration.symbol & ": unavailable native routine " & symbol)
          result.add fallbackImport
        elif qualifier.len > 0:
          raise newException(NativeArtifactError,
            "writeNativeBindings is required for qualified native template helpers")
      for line in projection.declaration.imports:
        result.add line
      result.add projection.declaration.body

proc writeNativeBindings*(config: NativeBindingsConfig, outputPath: string): bool =
  ## Writes a generated binding module and returns ``true`` when it changed.
  var files: seq[BindingFile]
  var (api, projections) = readBifNativeBindings(config.nimcacheDir, config.sourceRoot, config.sourcePath,
    config.libraryName, config.exportConfig)
  for file in generateStandIns(api, outputPath, config.libraryName,
      config.libraryNameStrdefine):
    files.add file
  if config.exportConfig.bindingModules.len == 0 and projections.len == 0:
    files.add (outputPath, generateNativeModule(api,
      libraryNameStrdefine = config.libraryNameStrdefine))
  else:
    files.add generateModuleHeaders(api, config.nimcacheDir, config.sourceRoot, outputPath,
      config.exportConfig.bindingModules, config.libraryNameStrdefine,
      sourcePath = config.sourcePath, projections = projections)
  for (path, generated) in files:
    let content = generated.relativeStandInImports(outputPath, path)
    if fileExists(path) and readFile(path) == content:
      continue
    if path.parentDir.len > 0:
      createDir(path.parentDir)
    writeFile(path, content)
    result = true
