import binny/native_dynlib/build
import std/os

let fixture = currentSourcePath.parentDir
var config = initNativeDynlibBuildConfig(
  fixture / "application/producer.nim",
  "libsubtypes",
  buildRoot = fixture / "cache",
  bindingsPath = fixture / "subtypes_abi.nim",
  exportConfigPath = fixture / "exports.json",
)
config.nimArgs =
  @["--mm:arc", "-d:useMalloc", "--noNimblePath", "--path:" & fixture / "application"]
when defined(release):
  config.nimArgs.add "-d:release"
when defined(subtypeVtables):
  config.nimArgs.add "--experimental:vtables"
when defined(subtypeOrcProducer):
  config.nimArgs[0] = "--mm:orc"

task subtype, "Build subtype fixture":
  config.buildNativeDynlibAndBindings()
