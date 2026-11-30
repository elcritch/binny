## A NimKit-shaped producer, modelled on merenda: a sigils-like shared agent
## base, stand-in Responder and View declared with their implementation, and
## inferred Control, Button and TableView with merenda's field defaults.
import std/[assertions, os, osproc, sequtils, strutils, tempfiles]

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
  for declaration in ["Responder* = ref object of agents.DynamicAgent",
      "View* = ref object of responders.Responder",
      "Control* = ref object of viewbase.View",
      "Button* = ref object of controls.Control",
      "TableView* = ref object of controls.Control",
      "xEnabled* {.align(8).}: bool = true",
      "TableViewOption* {.size: 1.} = enum",
      "AccessibilityTraits* = set[AccessibilityTrait]"]:
    doAssert declaration in generated, declaration & "\n" & generated

  # The consumer sees the shared dependency, never the application modules.
  discard run(@[
    compiler, "c", "-r", "--mm:arc", "-d:useMalloc", "--noNimblePath",
    "--path:" & temporary, "--path:" & temporary / "shared",
    "--nimcache:" & temporary / "consumer-cache",
    "--out:" & temporary / "consumer",
  ] & flags & @[temporary / "consumer.nim"])
  let manifest = readFile(temporary / "consumer-cache/consumer.json")
  doAssert "application/" notin manifest, "the consumer compiled producer source"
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
