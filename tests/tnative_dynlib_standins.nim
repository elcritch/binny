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

  # `Base` becomes a stand-in. Its module is inferred, and its public
  # descendant `ProducerChild` follows it without a configuration entry.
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
  discard run(@[compiler, "subtype", "--path:" & repo] & flags &
    @[temporary / "application/producer.nim"])

  let standIn = readFile(temporary / "subtypes_abi_standins/0/types.nim")
  doAssert "Base* = ref object of RootObj" in standIn, standIn
  doAssert "ProducerChild* = ref object of Base" in standIn, standIn
  doAssert "name*" in standIn and "data*" in standIn, standIn
  doAssert "secret" notin standIn, "private fields stay opaque"
  doAssert "UnusedChoice* = enum" in standIn, "enums move with their module"

  # The producer's source directory is deliberately absent from the path.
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

  completed = true
