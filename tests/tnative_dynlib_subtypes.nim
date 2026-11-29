import std/[assertions, os, osproc, sequtils, strutils, tempfiles]
import binny/native_dynlib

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
  let temporary = createTempDir("binny-native-subtypes-", "")
  var completed = false
  defer:
    if completed:
      removeDir(temporary)
    else:
      echo "Subtype fixture retained at ", temporary
  copyDir(currentSourcePath.parentDir / "fixtures/native_dynlib_subtypes", temporary)
  let repo = currentSourcePath.parentDir.parentDir
  writeFile(temporary / "nim.cfg", "--path:" & repo.escape & "\n")
  let source = temporary / "application/producer.nim"
  var flags: seq[string]
  when defined(release):
    flags.add "-d:release"
  discard run(@[compiler, "subtype", "--path:" & repo] & flags & @[source])
  let base =
    @[
      compiler,
      "c",
      "--mm:arc",
      "-d:useMalloc",
      "--noNimblePath",
      "--path:" & repo,
      "--path:" & temporary / "application",
      "--nimcache:" & temporary / "consumer-cache",
      "--out:" & temporary / "consumer",
    ] & flags
  var incremental = base
  incremental[1] = "ic"
  let unsupportedConsumer = execCmdEx(
    (incremental & @[temporary / "consumer.nim"]).mapIt(it.quoteShell).join(" ")
  )
  doAssert unsupportedConsumer.exitCode != 0
  doAssert "Shared subclassable native references require nim c" in
    unsupportedConsumer.output
  discard run(base & @["-r", temporary / "consumer.nim"])
  var exports = loadNativeExportConfig(temporary / "exports.json")
  exports.bindingModules = @[
    NativeBindingModule(path: "headers/widgets", sources: @["producer.nim"]),
    NativeBindingModule(path: "headers/base", sources: @["types.nim"]),
  ]
  let headers = initBifNativeBindingsConfig(
    source,
    temporary / "cache/c/producer",
    temporary / "cache/c/libsubtypes",
    source.parentDir,
    exports,
  )
  doAssert headers.writeNativeBindings(temporary / "split_abi.nim")
  let splitConsumer = temporary / "split_consumer.nim"
  writeFile(
    splitConsumer,
    readFile(temporary / "consumer.nim").replace(
      "import subtypes_abi", "import headers/[widgets, base]"
    ),
  )
  discard run(base & @["-r", splitConsumer])
  # The shared base must remain available for conversions even when only its
  # opaque descendant appears in the exported routine signatures.
  var descendantOnly = loadNativeExportConfig(temporary / "exports.json")
  descendantOnly.includeProcs = @[includeProc("makeHidden", "producer.nim")]
  descendantOnly.typeImports = descendantOnly.typeImports.filterIt(it.name == "Base")
  let minimal = initBifNativeBindingsConfig(
    source,
    temporary / "cache/c/producer",
    temporary / "cache/c/libsubtypes",
    source.parentDir,
    descendantOnly,
  )
  doAssert minimal.writeNativeBindings(temporary / "minimal_abi.nim")
  let minimalConsumer = temporary / "minimal_consumer.nim"
  writeFile(
    minimalConsumer,
    """
import minimal_abi
var baseCounter, childCounter: int
block:
  let widget = makeHidden(addr baseCounter, addr childCounter)
  let base: Base = widget
  doAssert base of Hidden
  doAssert not toOpaque(base, Hidden).isNil
doAssert baseCounter == 1 and childCounter == 1
""",
  )
  discard run(base & @["-r", minimalConsumer])
  # Equal layouts from separate source identities need not share Nim RTTI.
  let relocated = temporary / "relocated"
  createDir(relocated)
  copyFile(temporary / "application/types.nim", relocated / "types.nim")
  var relocatedBase = base
  for argument in relocatedBase.mitems:
    if argument == "--path:" & temporary / "application":
      argument = "--path:" & relocated
  let differentIdentity = execCmdEx(
    (relocatedBase & @["-r", temporary / "consumer.nim"]).mapIt(it.quoteShell).join(" ")
  )
  doAssert differentIdentity.exitCode != 0
  doAssert "incompatible Nim type identity" in differentIdentity.output
  let mismatched = execCmdEx(
    (base & @["-d:mismatchedSubtypeLayout", "-r", temporary / "consumer.nim"])
      .mapIt(it.quoteShell)
      .join(" ")
  )
  doAssert mismatched.exitCode != 0
  doAssert "PayloadSize() ==" in mismatched.output
  let orc = execCmdEx(
    (base & @["--mm:orc", temporary / "consumer.nim"]).mapIt(it.quoteShell).join(" ")
  )
  doAssert orc.exitCode != 0
  doAssert "ORC tracing is not supported" in orc.output
  # A producer can dispatch to an override defined only by the consumer when
  # both images explicitly enable Nim's experimental vtable dispatch.
  discard run(
    @[compiler, "subtype", "--path:" & repo, "-d:subtypeVtables"] & flags & @[source]
  )
  let wrongDispatchMode = execCmdEx(
    (base & @["-r", temporary / "consumer.nim"]).mapIt(it.quoteShell).join(" ")
  )
  doAssert wrongDispatchMode.exitCode != 0
  doAssert "matching producer and consumer Nim and ARC configurations" in
    wrongDispatchMode.output
  discard run(
    base &
      @["--experimental:vtables", "-d:subtypeVtables", "-r", temporary / "consumer.nim"]
  )
  completed = true
