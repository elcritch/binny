import std/[assertions, json, options, os, osproc, strutils, tempfiles]
import binny/native_dynlib
import binny/native_dynlib/staticlib

proc run(arguments: openArray[string]): string =
  var command: seq[string]
  for argument in arguments:
    command.add argument.quoteShell
  let executed = execCmdEx(command.join(" "))
  doAssert executed.exitCode == 0, command.join(" ") & "\n" & executed.output
  result = executed.output

let compiler = getCurrentCompilerExe()
let help = execCmdEx(compiler.quoteShell & " --fullhelp")
when defined(macosx) or defined(linux) or defined(freebsd) or defined(windows):
  if help.exitCode == 0 and "--genBif:on|off" in help.output and
      fileExists(compiler.parentDir / ("nifler" & ExeExt)):
    const fixture = currentSourcePath.parentDir / "fixtures/native_dynlib_c_exports"
    let
      temporary = createTempDir("binny-native-c-exports-", "")
      project = temporary / "fixture"
      application = project / "app"
      source = application / "producer.nim"
      cache = project / "build/cache"
      backend = cache / "backend"
      publicArchive = temporary / "public.a"
      library = temporary / DynlibFormat.replace("$1", "direct")
      exportsFile = temporary / "exports"
      bindings = temporary / "direct_abi.nim"
      consumer = temporary / "consumer.nim"
    var completed = false
    defer:
      if completed:
        removeDir(temporary)
      else:
        echo "C exports fixture retained at ", temporary
    createDir(cache)
    copyDir(fixture, project)
    # Exercise multiple batches of both reachability roots and inline wrappers.
    const batch_routines = 270
    let selected_path = application / "selected.nim"
    var selected_source = readFile(selected_path)
    for i in 0 ..< batch_routines:
      selected_source.add "\nproc batched" & $i & "*(x: int): int {.inline.} = x + " & $i & "\n"
    writeFile(selected_path, selected_source)
    let testFlags =
      when defined(addressSanitizer): @[
        "--passC:-fsanitize=address -fno-omit-frame-pointer", "--passL:-fsanitize=address",
        "-g", "--mangle:nim", "-d:noSignalHandler",
      ]
      elif defined(release): @["-d:release"]
      else: newSeq[string]()
    var arguments = @[
      compiler, "c", "--genBif:on", "--app:staticlib", "--mm:arc", "-d:useMalloc",
      "--nimcache:" & cache, "--out:" & backend, "--path:" & project,
    ]
    writeFile(cache / nativeCompilerPathsFilename, $(%*{"lib_paths": [project]}))
    arguments.add testFlags
    when defined(linux) or defined(freebsd):
      arguments.add "--passC:-fPIC"
    let excluded_mode = excludeProc("selectedMode", "selected.nim",
      paramTypes = some(@["var int"]))
    var config = initNativeExportConfig(
      excludeProcs = [excluded_mode],
      includeProcs = [
        includeProc("*", "producer.nim"),
        includeProc("otherMarker", "unrelated.nim"),
        includeProc("newImage", "../dep/common.nim"),
        includeProc("copy", "../dep/common.nim"),
        includeProc("*", "../dep/pixie.nim"),
        includeProc("*", "../other/common.nim"),
        includeProc("runeLenAt", "*lib/pure/unicode.nim"),
        includeProc("blend", "selected.nim",
          paramTypes = some(@["$pkg/dep/common.nim:Value", "../other/common.nim:Value", "int"])),
        includeProc("selectedArity", "selected.nim", paramTypes = some(newSeq[string]())),
        includeProc("selectedMode", "selected.nim"),
        includeProc("batched*", "selected.nim"),
        includeProc("selectedGeneric", "selected.nim", typeArgs = @["int"],
          paramTypes = some(@["int"])),
        includeProc("weightedTotal", "selected.nim", typeArgs = @["int"]),
      ],
      typeImports = [importType("DefaultPoint", "defaults", source = "../dep/defaults.nim")],
      defaultImports = [
        importDefault("InitialPoint", "../dep/defaults.nim", "defaults"),
        importDefault("offset", "../dep/defaults.nim", "defaults"),
      ],
    )
    config.bindingModules = @[
      NativeBindingModule(path: "headers/images", sources: @["../dep/pixie.nim"]),
      NativeBindingModule(path: "headers/model", sources: @["../dep/common.nim"]),
      NativeBindingModule(path: "headers/other", sources: @["../other/common.nim"]),
    ]
    var firstSources: seq[string]
    for rebuild in 0..1:
      if rebuild == 1:
        config.excludeProcs.add excludeProc("*", "producer.nim")
        # Inactive definitions and an old build description must not influence resolution.
        writeFile(cache / "stale.nim.c", """
void newImage_u0__OOZOOZOOZdepZcommon(void) {}
void copy_u0__OOZOOZOOZdepZcommon(void) {}
void copy_u1__OOZOOZOOZdepZcommon(void) {}
""")
        copyFile(backend & ".json", cache / "stale.json")
        writeFile(cache / "stale.c.nif", "not an active incremental artifact")
      discard run(arguments & @[source])
      if rebuild == 0:
        # A defaulted parameter still participates in the exact signature.
        var missing = initNativeExportConfig(includeProcs = [includeProc("blend", "selected.nim",
          paramTypes = some(@["$pkg/dep/common.nim:Value", "../other/common.nim:Value"]))])
        doAssertRaises NativeStaticLibError:
          discard publicRoutineSymbols(cache, application, missing, source)
        missing.requireMatches = false
        doAssert publicRoutineSymbols(cache, application, missing, source).len == 0
        let exclude_generic = initNativeExportConfig(
          includeProcs = [includeProc("selectedGeneric", "selected.nim")],
          excludeProcs = [excludeProc("selectedGeneric", "selected.nim",
            paramTypes = some(@["int", "int"]))],
        )
        doAssert publicRoutineSymbols(cache, application, exclude_generic, source).len == 2
        for node in parseFile(backend & ".json")["link"]:
          firstSources.add node.getStr
      let root = nativeCRootSourcePath(cache)
      doAssert prepareNativeRoutines(cache, application, source, root, config,
        cBuildManifest = backend & ".json") == ncbC
      doAssert readFile(root).count("\nmacro ") < batch_routines
      discard run(arguments & @[root])
      var activeObjects: seq[string]
      for node in parseFile(backend & ".json")["link"]:
        activeObjects.add node.getStr
      if rebuild == 0:
        var inactive = 0
        for objectPath in firstSources:
          let extension = objectPath.splitFile.ext
          if objectPath notin activeObjects and extension in [".o", ".obj"]:
            inc inactive
            doAssert fileExists(objectPath[0 ..< objectPath.len - extension.len])
        doAssert inactive > 0, "fixture must retain C artifacts from the first pass"
      # Both modules include the exact same file, but only producer.nim is
      # selected. Rooting by the include file would retain unrelated overloads.
      var checkedUnrelated = false
      for kind, path in walkDir(cache):
        if kind == pcFile and path.endsWith("unrelated.nim.c"):
          checkedUnrelated = true
          doAssert "includedValue" notin readFile(path)
      doAssert checkedUnrelated
      let exports = nativeExportSymbols(cache, application, config)
      var generics, batched: int
      for symbol in exports:
        if symbol.nifSymbol.startsWith("batched"):
          inc batched
        if symbol.nifSymbol.startsWith("readImage."):
          doAssert symbol.cSymbol.startsWith("binny_inline_")
        if symbol.nifSymbol.startsWith("selectedGeneric."):
          inc generics
      doAssert generics == 1
      doAssert batched == batch_routines
      let initSymbol = nativeInitSymbol(library, findSemanticBifPath(cache, source))
      writeNativeExportList(exportsFile, initSymbol, exports)
      var archiveArguments =
        when defined(macosx): @["/usr/bin/libtool", "-static", "-o", backend & ".a"]
        else: @["ar", "-rcs", backend & ".a"]
      for node in parseJson(readFile(backend & ".json"))["link"]:
        archiveArguments.add node.getStr
      discard run(archiveArguments)
      promoteNativeArchive(backend & ".a", publicArchive, exports)
      let linkerArgs = when defined(addressSanitizer): @["-fsanitize=address"]
                       else: newSeq[string]()
      linkNativeDynlib(publicArchive, library, exportsFile, initSymbol, linkerArgs = linkerArgs)
      let bindingConfig = initBifNativeBindingsConfig(source, cache, library, application, config)
      discard bindingConfig.writeNativeBindings(bindings)
      if rebuild == 0:
        let runtime = temporary / "direct_abi_parts/runtime.nim"
        let original = runtime.readFile()
        var conflicting = bindingConfig
        conflicting.exportConfig.bindingModules.add NativeBindingModule(
          path: "Direct_Abi_Parts/runtime", sources: @["producer.nim"],
        )
        doAssertRaises ValueError:
          discard conflicting.writeNativeBindings(bindings)
        doAssert runtime.readFile() == original
      writeFile(consumer, """
import direct_abi
from headers/images import nil
from headers/model import nil
from headers/other import nil
doAssert images.nativeLibrary == model.nativeLibrary
doAssert model.nativeLibrary == direct_abi.nativeLibrary
static:
  doAssert not compiles(other.copy(model.newImage(1, 2)))
  doAssert not compiles(images.copy(1))
  doAssert not declared(model.producerInitialized)
  doAssert not compiles(blend(other.Value(second: 4), model.Value(first: 3)))
  doAssert not compiles(selectedArity(5))
let shared: model.Image = images.readImage("shared")
doAssert model.copy(shared).width == 6
let modelRecord: images.Value = model.copy(model.Value(first: 3))
let otherRecord = other.copy(other.Value(second: 4))
doAssert modelRecord.first == 3 and otherRecord.second == 4
doAssert blend(modelRecord, otherRecord) == 17
doAssert selectedArity() == 12
var plainValue = 5
doAssert selectedMode(plainValue) == 8
doAssert plainValue == 5
doAssert selectedGeneric(4) == 9
doAssert batched0(7) == 7
doAssert batched269(7) == 276
var weight = 7
doAssert weightedTotal(4, weight) == 30
doAssert weight == 8
doAssert other.copy(2) == 102
let image: Image = newImage(4, 5)
image.data[0] = 9
let duplicate = copy(image)
doAssert duplicate != image
doAssert duplicate.width == 4 and duplicate.data[0] == 9
doAssert copy(image, 2).width == 6
let otherValue = newImage(4'u16, 5'u16)
doAssert otherValue == 9 and copy(1) == 101
doAssert producerInitialized()
when declared(producerValue):
  doAssert includedValue(5) == 42
  doAssert includedValue("yes") == "yes!"
  doAssert producerValue() == 112
  var narrow: int16
  var wide: int32
  applyOffset(narrow, 10)
  applyOffset(wide, 10)
  doAssert narrow == 13 and wide == 17
  nativeDefaults()
  doAssert nativeDefaults() == 46
  doAssert nativeDefaults(items = [1, 2], callback = proc(): int = 3, size = 4) == 55
  doAssert other.stampCalls() == 3
  doAssert nativeDefaults(stamp = 1) == 34
  doAssert other.stampCalls() == 3
  static: doAssert not compiles(requiresExplicitValue())
  doAssert requiresExplicitValue(3) == 3
  static:
    doAssert not compiles(block:
      returnsValue()
      discard
    )
  doAssert returnsValue() == 42
let loaded = readImage("direct")
doAssert loaded.width == 6 and loaded.height == 2
doAssert readImage(5).height == 3
doAssert readImage(1'u16) == 201
doAssert runeLenAt("a", 0) == 1
doAssert inheritedInline(12) == 13
doAssert sumValues([1, 2, 3]) == 6
doAssert consumeStrings(@["a", "b"]) == 2
doAssert borrowWidth(image) == 4
mutableWidth(image) = 7
doAssert borrowWidth(image) == 7
when declared(consumeOwned):
  proc testInlineSink() =
    doAssert releasedCount() == 0
    var owned = newOwned(41)
    doAssert consumeOwned(ensureMove(owned)) == 41
    doAssert releasedCount() == 1
    doAssert consumeOwned(newOwned(42)) == 42
    doAssert releasedCount() == 2
  testInlineSink()
""")
      discard run(@[
        compiler, "c", "-r", "--mm:arc", "-d:useMalloc", "--path:" & temporary,
        "--path:" & project / "dep",
        "--nimcache:" & temporary / "consumer-cache", "--out:" & temporary / "consumer",
      ] & testFlags & @[consumer])
      let manifest = readFile(temporary / "consumer-cache" / "consumer.json").replace('\\', '/')
      # Compiler cache paths encode separators, but retain these source basenames.
      for module in ["producer.nim", "common.nim", "pixie.nim", "selected.nim"]:
        doAssert module notin manifest
    completed = true
  else:
    echo "Skipping C exports test: compiler lacks BIF support"
