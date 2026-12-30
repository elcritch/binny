import std/[assertions, json, os, osproc, sequtils, strutils, tempfiles]
import binny/native_dynlib
import binny/native_dynlib/staticlib

proc run(arguments: openArray[string]): string =
  let command = quoteShellCommand(arguments)
  let executed = execCmdEx(command)
  doAssert executed.exitCode == 0, command & "\n" & executed.output
  executed.output

proc expectFailure(arguments: openArray[string], message: string) =
  let executed = execCmdEx(quoteShellCommand(arguments))
  doAssert executed.exitCode != 0 and message in executed.output, executed.output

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
  let generated = readFile(temporary / "subtypes_abi.nim")
  doAssert "PrivateContentView" notin generated
  doAssert "proc contentView*" notin generated
  doAssert "proc number*" notin generated
  let base =
    @[
      compiler,
      "c",
      "--mm:arc",
      "-d:useMalloc",
      "--noNimblePath",
      "--path:" & repo,
      "--path:" & temporary,
      "--path:" & temporary / "application",
      "--nimcache:" & temporary / "consumer-cache",
      "--out:" & temporary / "consumer",
    ] & flags
  var incremental = base
  incremental[1] = "ic"
  expectFailure(incremental & @[temporary / "consumer.nim"], "Shared subclassable native references require nim c")
  var cpp = base
  cpp[1] = "cpp"
  expectFailure(cpp & @["--compileOnly", temporary / "consumer.nim"], "Shared subclassable native references require nim c")
  discard run(base & @["-r", temporary / "consumer.nim"])
  var projectionConfig = parseFile(temporary / "exports.json")
  projectionConfig["bindingModules"] = %*{
    "headers/widgets": ["producer.nim"],
    "headers/base": ["types.nim", "../protocol.nim"],
    "headers/contracts_a": ["facade_a.nim"],
    "headers/contracts_b": ["facade_b.nim"],
    "headers/repeated": ["facade_repeat.nim"],
  }
  projectionConfig["clientSources"] = %*{"headers/widgets": ["clienthelpers.nim"]}
  projectionConfig["excludeDeclarations"] = %*[
    {"name": "skippedContract", "source": "../contracts_a.nim"},
    {"name": "scopedContract", "bindingModule": "headers/repeated"},
  ]
  let projectionConfigPath = temporary / "projection.json"
  writeFile(projectionConfigPath, $projectionConfig)
  let exports = loadNativeExportConfig(projectionConfigPath)
  let headers = initBifNativeBindingsConfig(
    source,
    temporary / "cache/c/producer",
    temporary / "cache/c/libsubtypes",
    source.parentDir,
    exports,
  )
  block unconfigured_descendant:
    var unchecked = headers
    unchecked.exportConfig.opaqueTypes = @[]
    try:
      discard unchecked.generateNativeBindings()
      doAssert false, "a reconstructed Hidden would have the wrong runtime identity"
    except ValueError as error:
      doAssert "inherits from shared Base" in error.msg, error.msg
      doAssert "proc makeHidden (producer.nim)" in error.msg, error.msg
      doAssert "proc roundtripHidden (producer.nim)" in error.msg, error.msg
  block explicit_private_signature:
    var explicit = headers
    explicit.exportConfig.includeProcs.add includeProc("contentView", "producer.nim")
    try:
      discard explicit.generateNativeBindings()
      doAssert false, "explicit private signatures must be rejected"
    except NativeStaticLibError as error:
      doAssert "PrivateContentView" in error.msg, error.msg
      doAssert "required by proc contentView (producer.nim)" in error.msg, error.msg
  doAssert headers.writeNativeBindings(temporary / "split_abi.nim")
  block shared_declaration_modules:
    # Projections exported through the same facades share one module, so a
    # consumer does not compile a C file per declaration.
    var shards: seq[string]
    for path in walkFiles(temporary / "split_abi_parts/publicDeclarations*.nim"):
      shards.add readFile(path)
    doAssert shards.len == 6, $shards.len
    doAssert shards.countIt("template withTiming*" in it and
      "iterator timingOffsets*" in it) == 1, shards.join("\n-----\n")
    doAssert shards.countIt("template parentDescription*" in it and
      "template projectedScoped*" notin it) == 1, shards.join("\n-----\n")
    doAssert shards.countIt("template projectedGroupedImports*" in it and
      "template projectedSelectiveImports*" in it and
      "template projectedConflictingAlias*" notin it) == 1, shards.join("\n-----\n")
  let splitConsumer = temporary / "split_consumer.nim"
  writeFile(
    splitConsumer,
    readFile(temporary / "consumer.nim").replace(
      "import subtypes_abi", "import headers/[widgets, base]"
    ),
  )
  discard run(base & @["-r", splitConsumer])
  let declarationConsumer = temporary / "declaration_consumer.nim"
  writeFile(
    declarationConsumer,
    """
import headers/base
static: doAssert not declared(decoratedLabel)
import headers/widgets, split_abi

doAssert formatLabel() == "widget!widget!"
doAssert formatLabel("test", LabelStyle.plain, 1) == "test"
doAssert widgets.clientLabel() == "clientclient"
doAssert split_abi.clientLabel() == "clientclient"
static: doAssert not declared(base.clientLabel)
doAssert decoratedLabel() == nativeDecoratedLabel()
doAssert widgets.widgetDescription() == "projected widget"
static: doAssert not compiles(useLabelStyle())
doAssert useLabelStyle(LabelStyle.annotated) == LabelStyle.annotated
""",
  )
  discard run(base & @["-r", declarationConsumer])
  let contractConsumer = temporary / "contract_consumer.nim"
  writeFile(contractConsumer, """
import std/assertions
from std/times import initDuration
import headers/[contracts_a, repeated]
from headers/base import nil
from headers/contracts_b import nil
from split_abi import nil
from subtypes_abi import nil

doAssert projectedContract() == 42
doAssert contracts_a.projectedContract() == 42
doAssert repeated.projectedContract() == 42
doAssert contracts_b.projectedContract() == 73
doAssert subtypes_abi.projectedContract() == 42
doAssert contracts_a.projectedScoped() == 3
doAssert projectedLevel(ContractLevel(5)) == 5
doAssert projectedAttributed(default(ContractAttributedString)) == sizeof(pointer)
doAssert projectedKind() == 1
doAssert subtypes_abi.projectedKind() == 1
doAssert projectedGroupedImports() == 21
doAssert projectedSelectiveImports() == 26
doAssert projectedConflictingAlias() == 73
static:
  doAssert base.UnusedChoice is split_abi.UnusedChoice
  doAssert not declared(contracts_a.parentDescription)
  doAssert not declared(subtypes_abi.parentDescription)
  doAssert not declared(contracts_a.projectedExcepted)
  doAssert not declared(contracts_a.projectedSkipped)
  doAssert not declared(split_abi.projectedSkipped)
  doAssert not declared(contracts_a.projectedPrivate)
  doAssert not declared(split_abi.PrivatePayload)
  doAssert not declared(contracts_a.PrivateKind)
  doAssert not declared(split_abi.PrivateKind)
  doAssert not declared(subtypes_abi.PrivateKind)
  doAssert not declared(split_abi.pkSecond)
  doAssert not declared(repeated.projectedScoped)
  doAssert not declared(base.withTiming)
  doAssert not declared(base.timingOffsets)
  doAssert not declared(contracts_b.withTiming)
  doAssert not declared(contracts_a.unselectedTiming)
  doAssert not declared(split_abi.unselectedTiming)
  doAssert not declared(contracts_a.initDuration)

var calls = 0
withTiming():
  doAssert lastTiming() == 5
  var offsets: seq[int64]
  for offset in timingOffsets(2):
    offsets.add offset
  doAssert offsets == @[5'i64, 6'i64]
  inc calls
doAssert calls == 1
doAssert lastTiming() == -1

doAssertRaises ValueError:
  repeated.withTiming((block:
    doAssert lastTiming() == 11
    raise newException(ValueError, "timed body failed")),
    delay = initDuration(milliseconds = 11))
doAssert lastTiming() == -1

subtypes_abi.withTiming():
  doAssert subtypes_abi.lastTiming() == 5
doAssert subtypes_abi.lastTiming() == -1
""")
  let contract_output = run(base & @["--hint[DuplicateModuleImport]:on", "-r", contractConsumer])
  doAssert "[DuplicateModuleImport]" notin contract_output, contract_output
  let manifest = readFile(temporary / "consumer-cache/consumer.json")
  let producer_modules = ["producer.nim", "timing.nim", "facade_a.nim",
      "facade_repeat.nim"]
  for module in producer_modules:
    doAssert module notin manifest, "native client compiled " & module
  block private_template_dependency:
    projectionConfig["includeTemplates"] = %*[
      {"name": "usesPrivateTiming", "source": "timing.nim"},
    ]
    writeFile(projectionConfigPath, $projectionConfig)
    var unsupported = headers
    unsupported.exportConfig = loadNativeExportConfig(projectionConfigPath)
    let output = temporary / "unsupported_abi.nim"
    try:
      discard unsupported.writeNativeBindings(output)
      doAssert false, "a projected template cannot call a private producer routine"
    except ValueError as error:
      doAssert "privateTiming" in error.msg, error.msg
    doAssert not fileExists(output)
  # The shared base must remain available for conversions even when only its
  # opaque descendant appears in the exported routine signatures.
  var descendantOnly = loadNativeExportConfig(temporary / "exports.json")
  descendantOnly.includeProcs = @[includeProc("makeHidden", "producer.nim")]
  descendantOnly.includeTemplates = @[]
  descendantOnly.includeIterators = @[]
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
  expectFailure(relocatedBase & @["-r", temporary / "consumer.nim"], "incompatible Nim type identity")
  expectFailure(
    base & @["--assertions:off", "-d:mismatchedSubtypeLayout", "-r", temporary / "consumer.nim"],
    "Base: incompatible payload size",
  )
  expectFailure(base & @["--mm:orc", temporary / "consumer.nim"], "ORC tracing is not supported")
  # A producer can dispatch to an override defined only by the consumer when
  # both images explicitly enable Nim's experimental vtable dispatch.
  discard run(
    @[compiler, "subtype", "--path:" & repo, "-d:subtypeVtables"] & flags & @[source]
  )
  let loadOnly = temporary / "load_only.nim"
  writeFile(loadOnly, "import subtypes_abi\ndiscard nativeLibrary\n")
  expectFailure(base & @["-r", loadOnly], "matching producer and consumer Nim and ARC configurations")
  expectFailure(base & @["--experimental:vtables", "-d:nimTypeNames", "-r", loadOnly],
    "incompatible Nim virtual method table layout")
  discard run(
    base &
      @["--experimental:vtables", "-d:subtypeVtables", "-r", temporary / "consumer.nim"]
  )
  expectFailure(@[compiler, "subtype", "--path:" & repo, "-d:subtypeOrcProducer"] & flags & @[source],
    "ORC tracing is not supported")
  let configPath = temporary / "exports.json"
  writeFile(configPath, readFile(configPath).replace("\"ExternalBase\"", "\"ExternalRef\""))
  expectFailure(@[compiler, "subtype", "--path:" & repo] & flags & @[source],
    "ExternalRef requires a concrete reference")
  completed = true
