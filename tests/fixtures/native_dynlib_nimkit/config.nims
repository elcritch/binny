import binny/native_dynlib/build
import std/os

let fixture = currentSourcePath.parentDir
var config = initNativeDynlibBuildConfig(
  fixture / "application/nimkit.nim",
  "libnimkit",
  buildRoot = fixture / "cache",
  bindingsPath = fixture / "nimkit_abi.nim",
  exportConfigPath = fixture / "exports.json",
)
config.nimArgs = @["--mm:arc", "-d:useMalloc", "--noNimblePath",
  "--path:" & fixture / "application", "--path:" & fixture / "shared"]
when defined(release):
  config.nimArgs.add "-d:release"

task nimkit, "Build the NimKit-shaped fixture library and bindings":
  config.buildNativeDynlibAndBindings()
