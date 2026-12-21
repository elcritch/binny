## Consumers subclass producer references through generated stand-in modules.
import std/[assertions, json, os, osproc, strutils, tempfiles]
import binny/native_dynlib

proc run(arguments: openArray[string]): string =
  let command = quoteShellCommand(arguments)
  let executed = execCmdEx(command)
  doAssert executed.exitCode == 0, command & "\n" & executed.output
  executed.output

let compiler = getCurrentCompilerExe()
let help = execCmdEx(compiler.quoteShell & " --fullhelp")
if help.exitCode == 0 and "--genBif:on|off" in help.output and
    fileExists(compiler.parentDir / ("nifler" & ExeExt)):
  let temporary = createTempDir("binny-native-standins-", "")
  var completed = false
  defer:
    if completed:
      removeDir(temporary)
    else:
      echo "Stand-in fixture retained at ", temporary
  copyDir(currentSourcePath.parentDir / "fixtures/native_dynlib_subtypes", temporary)
  let repo = currentSourcePath.parentDir.parentDir
  writeFile(temporary / "nim.cfg", "--path:" & repo.escape & "\n")

  proc patch(path, old, new: string) =
    let content = readFile(path)
    doAssert old in content, path & " lacks " & old
    writeFile(path, content.replace(old, new))

  # Cover mirrored containers and defaults, private alignment, a sized enum
  # and inheritance through an alias.
  let types = temporary / "application/types.nim"
  patch(types, "    name*: string\n", """    name*: string = "producer-default"
    labels*: seq[string]
    levels*: array[3, int]
    aligned {.align: 32.}: int
    state*: UnusedChoice = UnusedChoice.secondChoice
    choices*: set[UnusedChoice] = {firstChoice, secondChoice}
    flags*: set[Flag] = {flagA, flagC}
    number*: uint8 = 7'u8
    pointerField*: pointer = nil
    when true:
      activeNote*: string
    case variant*: UnusedChoice
    of firstChoice:
      first*: int
    of secondChoice:
      second*: string
""")
  # Fields name the enum, so declare it first, with a size and a display string.
  # `Flag` lives in another module that is not imported, as merenda's
  # `TableViewOption` does, so the bindings reconstruct it.
  patch(types, "type UnusedChoice* = enum\n  firstChoice, secondChoice\n", "")
  writeFile(temporary / "application/flags.nim",
    "type Flag* = enum\n  flagA, flagB, flagC = \"see\"\n")
  let protocolModule = temporary / "protocol.nim"
  writeFile(protocolModule, readFile(protocolModule) &
    "\ntype Flag* = enum\n  externalFlag\n")
  writeFile(types, """import flags
export flags

type UnusedChoice* {.size: 8.} = enum
  firstChoice, secondChoice = "Second choice"

""" & readFile(types))
  writeFile(types, readFile(types) & """

type
  BaseAlias* = Base
  AliasChild* = ref object of BaseAlias
    note*: string
  UnusedChild* = ref object of Base
    unusedDefault: string = "producer only"
""")
  writeFile(temporary / "application/limits.nim", """
proc upperBound*(): float32 = float32.high
""")
  writeFile(temporary / "application/producer.nim",
    readFile(temporary / "application/producer.nim") & """
import flags, limits
proc choice*(): UnusedChoice = secondChoice
proc makeAliasChild*(): AliasChild = AliasChild(name: "alias", note: "via alias")
type
  ChildAlias* = ProducerChild
  MiddleAlias* = ChildAlias
  FinalAlias* = MiddleAlias
proc roundtripAlias*(child: ChildAlias): ChildAlias = child
proc roundtripAliases*(children: seq[FinalAlias]): seq[FinalAlias] = children
proc visitLabel(value: Base, visit: proc(label: string) {.closure.}) =
  visit(value.name)
proc combineLabels*(prefix, value: Base): string =
  var combined: string
  visitLabel(value, proc(label: string) = combined = prefix.name & label)
  combined
proc labelCount*(x: Base): int = x.labels.len
proc hasFlag*(x: Base, flag: flags.Flag): bool = flag in x.flags

type DefaultOptions* = object
  count*: int

proc defaultInputCount*(options = DefaultOptions(), input: seq[string] = @[]): int =
  options.count + input.len
proc defaultLabels*(labels: openArray[string] = ["OK", "Cancel"]): string =
  labels[0] & " / " & labels[1]
proc defaultLevels*(levels: seq[int] = @[4, 9]): int =
  levels[0] + levels[1]
proc defaultUpperBound*(value = float32.high): float32 = value
proc defaultLowerBound*(value = int16.low): int16 = value
doAssert upperBound() == defaultUpperBound()
method checkedName*(x: Base): string {.base.} =
  if x.name.len == 0:
    raise newException(ValueError, "missing name")
  x.name
method checkedName*(x: ProducerChild): string =
  if x.data.len == 0:
    raise newException(ValueError, "missing child data")
  x.data
""")

  # `Base` becomes a stand-in. Its module is inferred, and its public
  # descendants follow it without a configuration entry.
  var exports = parseFile(temporary / "exports.json")
  var imports = newJArray()
  for item in exports["typeImports"]:
    if item["name"].getStr == "Base":
      imports.add %*{"name": "Base", "source": "types.nim", "standIn": true}
    else:
      imports.add item
  exports["typeImports"] = imports
  writeFile(temporary / "exports.json", $exports)

  var flags: seq[string]
  when defined(release):
    flags.add "-d:release"
  let build = @[compiler, "subtype", "--path:" & repo] & flags &
    @[temporary / "application/producer.nim"]
  discard run(build)

  let standIn = readFile(temporary / "subtypes_abi_standins/0/types.nim")
  doAssert "Base* = ref object of RootObj" in standIn, standIn
  doAssert "ProducerChild* = ref object of Base" in standIn, standIn
  doAssert "name*" in standIn and "data*" in standIn, standIn
  doAssert "secret" notin standIn, "private fields stay opaque"
  doAssert "UnusedChoice* {.size: 8.} = enum" in standIn, "enums keep their size"
  doAssert "AliasChild* = ref object of Base" in standIn, standIn
  doAssert "UnusedChild" notin standIn
  doAssert "binny-stand-in" notin readFile(temporary / "subtypes_abi_parts/runtime.nim")

  # The producer's source directory is deliberately absent from the path.
  let consumer = temporary / "standin_consumer.nim"
  writeFile(consumer, readFile(consumer) & """

block aliasOfInferredStandIn:
  static:
    doAssert ChildAlias is ProducerChild
    doAssert FinalAlias is ProducerChild
  let child = ChildAlias(data: "alias")
  doAssert roundtripAlias(child).data == "alias"
  doAssert roundtripAliases(@[child])[0].data == "alias"
  doAssert combineLabels(Base(name: "one"), Base(name: " two")) == "one two"
  doAssert hasFlag(child, flagA)

block emptyDefaults:
  doAssert defaultInputCount() == 0
  doAssert defaultInputCount(input = @["one"]) == 1
  doAssert defaultInputCount(DefaultOptions(count: 2)) == 2
  doAssert defaultLabels() == "OK / Cancel"
  doAssert defaultLevels() == 13
  doAssert defaultUpperBound() == float32.high
  doAssert defaultLowerBound() == int16.low
  doAssert checkedName(Base(ChildAlias(data: "alias"))) == "alias"
  doAssertRaises(ValueError):
    discard checkedName(Base(ChildAlias()))
""")
  discard run(@[
    compiler, "c", "-r", "--mm:arc", "-d:useMalloc", "--noNimblePath",
    "--path:" & repo, "--path:" & temporary,
    "--nimcache:" & temporary / "standin-cache",
    "--out:" & temporary / "standin_consumer",
  ] & flags & @[temporary / "standin_consumer.nim"])
  let manifest = readFile(temporary / "standin-cache/standin_consumer.json")
  doAssert "application/" notin manifest, "a stand-in consumer compiled producer source"

  block string_generator:
    let config = initBifNativeBindingsConfig(
      temporary / "application/producer.nim",
      temporary / "cache/c/producer",
      temporary / "cache/c/libsubtypes",
      temporary / "application",
      loadNativeExportConfig(temporary / "exports.json"),
    )
    try:
      discard config.generateNativeBindings()
      doAssert false, "a single generated module cannot hold stand-ins"
    except ValueError as error:
      doAssert "writeNativeBindings" in error.msg, error.msg

  block reordered_library:
    # A rebuilt library with moved fields must stop the old consumer at load.
    let original = readFile(types)
    patch(types, "    name*: string = \"producer-default\"\n    labels*: seq[string]\n",
      "    labels*: seq[string]\n    name*: string = \"producer-default\"\n")
    discard run(build)
    let stale = execCmdEx(quoteShell(temporary / "standin_consumer"))
    doAssert stale.exitCode != 0 and "no longer matches the loaded library" in stale.output,
      stale.output
    writeFile(types, original)

  block unreproducible_defaults:
    # Consumer-built objects would skip these initializers.
    let original = readFile(types)
    for (old, new, field) in [
      ("    secret: string\n", "    secret: string = \"hidden\"\n", "secret"),
      ("      activeNote*: string\n", "      activeNote*: string = \"on\"\n", "activeNote"),
      ("    case variant*: UnusedChoice\n",
        "    case variant*: UnusedChoice = secondChoice\n", "variant"),
    ]:
      patch(types, old, new)
      let failed = execCmdEx(quoteShellCommand(build))
      doAssert failed.exitCode != 0 and "cannot initialize field " & field in failed.output,
        failed.output
      writeFile(types, original)

  block relocated_bindings:
    # Released bindings move away from the producer, often into the consumer's
    # package. Imports and type identities must not depend on where they live.
    discard run(build)
    let relocated = temporary / "consumerapp"
    createDir(relocated)
    writeFile(relocated / "consumerapp.nimble", "")
    for name in ["subtypes_abi_parts", "subtypes_abi_standins"]:
      moveDir(temporary / name, relocated / name)
    for path in walkFiles(temporary / "subtypes_abi*.nim"):
      moveFile(path, relocated / path.extractFilename)
    copyFile(consumer, relocated / consumer.extractFilename)
    discard run(@[
      compiler, "c", "-r", "--mm:arc", "-d:useMalloc", "--noNimblePath",
      # The fixture root still supplies shared modules such as `protocol`.
      "--path:" & repo, "--path:" & relocated, "--path:" & temporary,
      "--nimcache:" & temporary / "relocated-cache",
      "--out:" & relocated / "standin_consumer",
    ] & flags & @[relocated / "standin_consumer.nim"])
  completed = true
