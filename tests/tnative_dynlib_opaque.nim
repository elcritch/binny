import std/[assertions, json, os, osproc, sequtils, strutils, tempfiles]
import binny/native_dynlib
import binny/native_dynlib/bifreader
import binny/native_dynlib/staticlib

proc run(arguments: openArray[string]): string =
  var command: seq[string]
  for argument in arguments:
    command.add argument.quoteShell
  let executed = execCmdEx(command.join(" "))
  doAssert executed.exitCode == 0, command.join(" ") & "\n" & executed.output
  executed.output

let compiler = getCurrentCompilerExe()
let help = execCmdEx(compiler.quoteShell & " --fullhelp")
if help.exitCode == 0 and "--genBif:on|off" in help.output and
    fileExists(compiler.parentDir / ("nifler" & ExeExt)):
  let temporary = createTempDir("binny-native-opaque-", "")
  var completed = false
  defer:
    if completed:
      removeDir(temporary)
    else:
      echo "Opaque fixture retained at ", temporary
  copyDir(currentSourcePath.parentDir / "fixtures/native_dynlib_opaque", temporary)
  writeFile(
    temporary / "nim.cfg",
    "--path:" & currentSourcePath.parentDir.parentDir.escape & "\n",
  )
  var flags: seq[string]
  when defined(release):
    flags.add "-d:release"
  when defined(addressSanitizer):
    flags.add [
      "-d:addressSanitizer", "-d:noSignalHandler",
      "--passC:-fsanitize=address -fno-omit-frame-pointer -g",
      "--passL:-fsanitize=address",
    ]
  let source = temporary / "application/producer.nim"
  let cache = temporary / "cache/c/producer"
  discard run(
    @[compiler, "opaque", "--path:" & currentSourcePath.parentDir.parentDir] & flags &
      @[source]
  )
  let tool = temporary / "cache/c/tool" / ("native_dynlib" & ExeExt)
  let tool_mtime = getLastModificationTime(tool)
  let manifest = parseFile(cache / "native_backend.json")
  doAssert manifest["link"].len > 0
  doAssert not fileExists(manifest["outputFile"].getStr)
  doAssert fileExists(temporary / "cache/c/libopaque.private.a")
  let generated = readFile(temporary / "opaque_abi.nim")
  doAssert not generated.splitLines.anyIt(it.startsWith("import "))
  doAssert "graphics" notin generated
  doAssert "PrivateWidget" notin generated
  doAssert "proc privateWidget*" notin generated
  doAssert "proc privateWidgets*" notin generated
  doAssert "proc inspectPrivateWidget*" notin generated
  doAssert generated.count("proc captionLength*") == 1
  let base =
    @[
      compiler,
      "c",
      "--mm:arc",
      "-d:useMalloc",
      "--noNimblePath",
      "--path:" & currentSourcePath.parentDir.parentDir,
      "--path:" & temporary,
      "--nimcache:" & temporary / "consumer-cache",
      "--out:" & temporary / "consumer",
    ] & flags
  discard run(base & @["-r", temporary / "consumer.nim"])
  for source in parseFile(temporary / "consumer-cache/consumer.json")["compile"]:
    doAssert "backend.nim" notin source[0].getStr
    doAssert "producer.nim" notin source[0].getStr
  # Repeat generation against a warm producer cache.
  discard run(
    @[compiler, "opaque", "--path:" & currentSourcePath.parentDir.parentDir] & flags &
      @[source]
  )
  doAssert getLastModificationTime(tool) == tool_mtime
  doAssert readFile(temporary / "opaque_abi.nim") == generated
  discard run(base & @["-r", temporary / "consumer.nim"])
  let rejected = execCmdEx(
    (base & @["--mm:orc", temporary / "consumer.nim"]).mapIt(it.quoteShell).join(" ")
  )
  doAssert rejected.exitCode != 0
  doAssert "ORC tracing is not supported" in rejected.output
  var config = loadNativeExportConfig(temporary / "exports.json")
  for (name, kind) in [("privateWidget", "proc"), ("privateWidgets", "proc"),
      ("inspectPrivateWidget", "proc"), ("captionLength", "method")]:
    var explicit = config
    explicit.includeProcs.add includeProc(name, "producer.nim")
    try:
      discard readBifNativeApi(cache, source.parentDir, source, "libopaque", explicit)
      doAssert false, "explicit private signatures must be rejected"
    except NativeStaticLibError as error:
      doAssert "needs a public type declaration" in error.msg, error.msg
      doAssert "PrivateWidget" in error.msg, error.msg
      doAssert "required by " & kind & " " & name & " (producer.nim)" in error.msg,
        error.msg
  block explicit_private_parameter:
    let path = temporary / "private-parameter.json"
    let explicit = parseFile(temporary / "exports.json")
    explicit["includeProcs"].add %*{
      "source": "producer.nim", "name": "caption*",
      "paramTypes": ["producer.nim:PrivateWidget"]}
    writeFile(path, $explicit)
    try:
      discard readBifNativeApi(
        cache, source.parentDir, source, "libopaque", loadNativeExportConfig(path))
      doAssert false, "a parameter filter must not silently skip a private signature"
    except NativeStaticLibError as error:
      doAssert "needs a public type declaration" in error.msg, error.msg
      doAssert "required by method captionLength (producer.nim)" in error.msg, error.msg
    explicit["includeProcs"][^1]["paramTypes"] = %*["widgets.nim:Widget"]
    writeFile(path, $explicit)
    let api = readBifNativeApi(
      cache, source.parentDir, source, "libopaque", loadNativeExportConfig(path))
    doAssert api.procs.countIt(it.name == "captionLength") == 1
  block:
    var module_exports = config
    module_exports.bindingModules = @[
      NativeBindingModule(path: "headers/buttons", sources: @["producer.nim"]),
      NativeBindingModule(path: "headers/widgets", sources: @["widgets.nim"]),
    ]
    let bindings_config = initBifNativeBindingsConfig(
      source, cache, cache.parentDir / "libopaque", source.parentDir,
      module_exports,
    )
    doAssert bindings_config.writeNativeBindings(temporary / "opaque_abi.nim")
    let consumer = temporary / "header_consumer.nim"
    writeFile(consumer, """
import headers/buttons
from headers/widgets import nil
static:
  doAssert not compiles(buttons.isNil(default(widgets.Widget)))
  doAssert not compiles(buttons.`==`(default(widgets.Widget), default(widgets.Widget)))
var button = newButton("Run")
let owner: widgets.Widget = button
button = nil
doAssert button.isNil and button == default(Button)
doAssert not widgets.isNil(owner)
doAssert widgetCaption(owner) == "Run"
doAssert widgetCaption() == ""
""")
    discard run(base & @["-r", consumer])
    let selective = temporary / "selective_consumer.nim"
    writeFile(selective, """
from headers/buttons import
  widgetCaption, missingStates, explicitNilChoice, ambiguousNilChoice, ordinaryNilChoice

doAssert widgetCaption() == ""
doAssert widgetCaption(nil) == ""
doAssert missingStates()
doAssert missingStates(nil)
doAssert missingStates(nil, nil)
doAssert missingStates(widget = nil)
doAssert explicitNilChoice() == 1
doAssert explicitNilChoice(nil) == 2
static: doAssert not compiles(ambiguousNilChoice(nil))
doAssert ordinaryNilChoice(nil) == 2
""")
    discard run(base & @["-r", selective])
  block:
    var mixed = config
    mixed.opaqueTypes = mixed.opaqueTypes.filterIt(it.name != "Button")
    let api = readBifNativeApi(cache, source.parentDir, source, "libopaque", mixed)
    doAssert api.types.anyIt(it.name == "Button" and it.opaqueRootRef)
  config.opaqueTypes.add opaqueType("Missing", "producer.nim")
  doAssertRaises NativeStaticLibError:
    discard initBifNativeBindingsConfig(
        source, cache, "libopaque", source.parentDir, config
      )
      .generateNativeBindings()
  config.opaqueTypes = @[opaqueType("NativeState", "backend.nim")]
  doAssertRaises NativeStaticLibError:
    discard readBifNativeApi(cache, source.parentDir, source, "libopaque", config)
  config.opaqueTypes =
    @[opaqueType("NativeState", "producer.nim"), opaqueType("State", "../backend.nim")]
  try:
    discard readBifNativeApi(cache, source.parentDir, source, "libopaque", config)
    doAssert false, "opaque ABI identity collisions must be rejected"
  except NativeBifError as error:
    doAssert "same ABI type" in error.msg
  config.opaqueTypes = @[opaqueType("NativeState", "producer.nim")]
  config.typeImports = @[importType("NativeState", "backend", source = "producer.nim")]
  try:
    discard readBifNativeApi(cache, source.parentDir, source, "libopaque", config)
    doAssert false, "imported/opaque overlap must be rejected"
  except NativeBifError as error:
    doAssert "both imported and opaque" in error.msg
  let rejectedProducer = execCmdEx(
    (
      @[
        compiler,
        "opaque",
        "--path:" & currentSourcePath.parentDir.parentDir,
        "-d:opaqueOrcProducer",
      ] & flags & @[source]
    )
    .mapIt(it.quoteShell)
    .join(" ")
  )
  doAssert rejectedProducer.exitCode != 0
  doAssert "ORC tracing is not supported" in rejectedProducer.output
  completed = true
