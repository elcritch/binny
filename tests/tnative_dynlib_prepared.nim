## Exercise repeated builds through the public NimScript driver.
import std/[assertions, os, osproc, strutils, tempfiles]

const
  fixtureConfig = """
import binny/native_dynlib/build
import std/os
let base = currentSourcePath.parentDir
var config = initNativeDynlibBuildConfig(
  base / "src/plugin.nim", "libplugin",
  buildRoot = base / "build",
  bindingsPath = base / "plugin_abi.nim",
  exportConfigPath = base / "exports.json",
  backend = "$1",
  reusePreparedRoot = not defined(uncached),
)
config.nimArgs = @["--mm:arc", "-d:useMalloc", "--noNimblePath"]
task plugin, "Build the fixture":
  when defined(extraFlag):
    config.nimArgs.add "-d:extraFlag"
  config.buildNativeDynlibAndBindings()
"""
  initial = """
import feature
when isMainModule:
  static: echo "producer discovery"
proc increment*(value: int): int = value + 1
"""

proc run(args: openArray[string]): string =
  let command = quoteShellCommand(args)
  let execution = execCmdEx(command)
  doAssert execution.exitCode == 0, command & "\n" & execution.output
  execution.output

proc checkBackend(compiler, backend: string) =
  let
    repo = currentSourcePath.parentDir.parentDir
    fixture = createTempDir("binny-prepared-" & backend & "-", "")
    source = fixture / "src/plugin.nim"
    exports = fixture / "exports.json"
    bindings = fixture / "plugin_abi.nim"
    cache = fixture / "build" / backend
    snapshot = cache / "binny_prepared.json"
    consumer = fixture / ("consumer" & ExeExt)
  defer: removeDir(fixture)
  createDir(fixture / "src")
  writeFile(fixture / "nim.cfg", "--path:" & repo.escape & "\n")
  writeFile(fixture / "config.nims", fixtureConfig % backend)
  writeFile(exports, "{}")
  writeFile(fixture / "src/feature.nim", "proc bonus*(): int = 100\n")
  writeFile(source, initial)

  proc build(reused: bool, flags: seq[string] = @[]) =
    let output = run(@[compiler, "plugin"] & flags & @[source])
    # C builds prepare the root during their only pass, where the producer is
    # an import rather than the main module.
    let expectReused = reused and backend == "ic"
    doAssert ("Binny reused the prepared C root" in output) == expectReused, output
    if backend == "c":
      doAssert "producer discovery" notin output, output

  build(false, @["-d:uncached"])
  doAssert not fileExists(snapshot)
  build(false)
  doAssert fileExists(snapshot) == (backend == "ic")
  doAssert "proc bonus*" in readFile(bindings)
  let original_bindings = readFile(bindings)
  writeFile(fixture / "consumer.nim", "import plugin_abi\necho increment(40)\n")
  discard run([compiler, "c", "--mm:arc", "-d:useMalloc", "--noNimblePath",
    "--nimcache:" & fixture / "consumer-cache", "--out:" & consumer, fixture / "consumer.nim"])
  doAssert run([consumer]).strip == "41"

  # `nim ic` must first rebuild an empty cache.
  removeDir(cache / "producer")
  removeFile(bindings)
  build(false)
  doAssert readFile(bindings) == original_bindings
  let edited = initial.replace("value + 1", "value + 2")
  writeFile(source, edited)
  build(true)
  doAssert run([consumer]).strip == "42"

  let verified = if fileExists(snapshot): readFile(snapshot) else: ""
  writeFile(source, edited & "discard unknownPreparedSymbol()\n")
  let failure = execCmdEx(quoteShellCommand([compiler, "plugin", source]))
  doAssert failure.exitCode != 0 and "unknownPreparedSymbol" in failure.output
  if backend == "ic":
    doAssert readFile(snapshot) == verified

  let expanded = edited & "proc twice*(value: int): int = value * 2\n"
  writeFile(source, expanded)
  build(false)
  doAssert "proc twice*" in readFile(bindings)
  writeFile(source, edited)
  build(false)
  doAssert "proc twice*" notin readFile(bindings)

  # The old generated root still imports feature directly.
  writeFile(source, edited.replace("import feature", ""))
  build(false)
  doAssert "proc bonus*" notin readFile(bindings)
  build(true)
  build(false, @["-d:extraFlag"])
  writeFile(snapshot, "{broken")
  build(false, @["-d:extraFlag"])
  writeFile(source, expanded)
  build(false, @["-d:extraFlag"])
  writeFile(exports, """{"excludeProcs":[{"name":"increment","source":"plugin.nim"}]}""")
  build(false, @["-d:extraFlag"])
  doAssert "proc increment*" notin readFile(bindings)
  doAssert "proc twice*" in readFile(bindings)

let compiler = getCurrentCompilerExe()
if "--genBif:on|off" in run([compiler, "--fullhelp"]) and
    fileExists(compiler.parentDir / ("nifler" & ExeExt)):
  for backend in ["c", "ic"]:
    checkBackend(compiler, backend)
else:
  echo "Skipping prepared native roots (requires --genBif and nifler)"
