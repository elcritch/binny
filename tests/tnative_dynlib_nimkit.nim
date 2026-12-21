## A NimKit-shaped producer, modelled on merenda: a sigils-like shared agent
## base, stand-in Responder and View declared with their implementation, and
## inferred Control, Button and TableView with merenda's field defaults.
import std/[assertions, os, osproc, sequtils, strutils, tempfiles]
import binny/native_dynlib

proc run(arguments: openArray[string]): string =
  let command = quoteShellCommand(arguments)
  let executed = execCmdEx(command)
  doAssert executed.exitCode == 0, command & "\n" & executed.output
  executed.output

let compiler = getCurrentCompilerExe()
let help = execCmdEx(compiler.quoteShell & " --fullhelp")
let repo = currentSourcePath.parentDir.parentDir
let dependencies = [repo / "deps/bumpy/src", repo / "deps/vmath/src", repo / "deps/chroma/src"]
if help.exitCode == 0 and "--genBif:on|off" in help.output and
    fileExists(compiler.parentDir / ("nifler" & ExeExt)) and
    dependencies.allIt(dirExists(it)):
  let temporary = createTempDir("binny-native-nimkit-", "")
  var completed = false
  defer:
    if completed:
      removeDir(temporary)
    else:
      echo "NimKit fixture retained at ", temporary
  copyDir(currentSourcePath.parentDir / "fixtures/native_dynlib_nimkit", temporary)
  var paths = @[repo] & @dependencies
  var cfg = ""
  for path in paths:
    cfg.add "--path:" & path.escape & "\n"
  writeFile(temporary / "nim.cfg", cfg)

  var flags: seq[string]
  when defined(release):
    flags.add "-d:release"
  discard run(@[compiler, "nimkit"] & flags & @[temporary / "application/nimkit.nim"])

  let standIns = temporary / "nimkit_abi_standins"
  doAssert fileExists(standIns / "binnyStandInEnums.nim")
  var generated = ""
  for path in walkDirRec(standIns):
    generated.add readFile(path)
  let runtime = readFile(temporary / "nimkit_abi.nim")
  for name in ["StyleRole", "StyleInsets", "StyleRoles", "StyleValue", "StyleScale", "StyleUnit"]:
    doAssert not (generated & runtime).splitLines.anyIt(it.strip.startsWith(name & "*")),
      name & " must be imported"
    doAssert "export stylevalues." & name in runtime, name & " must be re-exported"
  doAssert "UnusedStyleValue" notin runtime
  for (name, base) in [("Responder", "DynamicAgent"), ("View", "Responder"),
      ("Control", "View"), ("Button", "Control"), ("TableView", "Control")]:
    doAssert generated.splitLines.anyIt(
      it.strip.startsWith(name & "* = ref object of ") and it.endsWith("." & base)),
      name & " must inherit " & base
  for declaration in ["xEnabled* {.align(8).}: bool = true",
      "TableViewOption* {.size: 1.} = enum",
      "AccessibilityTraits* = set[AccessibilityTrait]"]:
    doAssert declaration in generated, declaration & "\n" & generated

  # The consumer sees the shared dependency, never the application modules.
  let consumer_args = @[
    compiler, "c", "-r", "--mm:arc", "-d:useMalloc", "--noNimblePath",
    "--path:" & temporary, "--path:" & temporary / "shared",
    "--nimcache:" & temporary / "consumer-cache",
    "--out:" & temporary / "consumer",
  ] & flags
  discard run(consumer_args & @[temporary / "consumer.nim"])
  let manifest = readFile(temporary / "consumer-cache/consumer.json")
  doAssert "application/" notin manifest, "the consumer compiled producer source"
  block relocated_shared_types:
    let original_shared = temporary / "shared"
    let relocated_shared = temporary / "relocated-shared"
    copyDir(original_shared, relocated_shared)
    let relocated_args = consumer_args.mapIt(
      if it == "--path:" & original_shared: "--path:" & relocated_shared else: it)
    let consumer = temporary / "consumer.nim"
    let failure = execCmdEx(quoteShellCommand(relocated_args & @[consumer]))
    doAssert failure.exitCode != 0 and
      "shared subclassable reference has incompatible Nim type identity" in failure.output,
      failure.output
    discard run(relocated_args & @[
      "-d:agentTypeSource=" & expandFilename(original_shared / "agents.nim"), consumer,
    ])
  block split_bindings:
    var exports = loadNativeExportConfig(temporary / "exports.json")
    exports.bindingModules = @[
      NativeBindingModule(path: "headers/nimkit", sources: @["nimkit.nim"]),
    ]
    let bindings = initBifNativeBindingsConfig(
      expandFilename(temporary / "application/nimkit.nim"), temporary / "cache/c/producer",
      temporary / "cache/c/libnimkit", expandFilename(temporary / "application"), exports,
    )
    doAssert bindings.writeNativeBindings(temporary / "split_abi.nim")
    let consumer = temporary / "split_consumer.nim"
    writeFile(consumer, readFile(temporary / "consumer.nim").replace(
      "import nimkit_abi", "import headers/nimkit"))
    discard run(consumer_args & @[consumer])
    let manifest = readFile(temporary / "consumer-cache/consumer.json")
    doAssert "application/" notin manifest, "the split consumer compiled producer source"
  block private_module_imports:
    var exports = loadNativeExportConfig(temporary / "exports.json")
    for item in exports.typeImports.mitems:
      if item.name == "*": item.exported = false
    let bindings = initBifNativeBindingsConfig(
      expandFilename(temporary / "application/nimkit.nim"), temporary / "cache/c/producer",
      temporary / "cache/c/libnimkit", expandFilename(temporary / "application"), exports,
    )
    doAssert bindings.writeNativeBindings(temporary / "private_abi.nim")
    let runtime = readFile(temporary / "private_abi.nim")
    doAssert "export stylevalues." notin runtime
    let consumer = temporary / "private_consumer.nim"
    writeFile(consumer, readFile(temporary / "consumer.nim").replace(
      "import nimkit_abi", "import private_abi"))
    discard run(consumer_args & @[consumer])
  block generic_opaque_type:
    # Selecting a generic type itself names the specialization to declare.
    let exports = temporary / "exports.json"
    let original = readFile(exports)
    writeFile(exports, original.replace("\"name\": \"FloatAnimation\"",
      "\"name\": \"ValueAnimation\""))
    let failed = execCmdEx(quoteShellCommand(@[compiler, "nimkit"] & flags &
      @[temporary / "application/nimkit.nim"]))
    doAssert failed.exitCode != 0 and
      "opaque native type ValueAnimation is generic" in failed.output, failed.output
    writeFile(exports, original)
  completed = true
