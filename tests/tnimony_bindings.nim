import std/[os, osproc, sequtils, strutils, tempfiles]

proc run(command: openArray[string]) =
  let line = command.mapIt(it.quoteShell).join(" ")
  let (output, status) = execCmdEx(line)
  doAssert status == 0, line & "\n" & output

let nimony = getEnv("NIMONY", findExe("nimony"))
if nimony.len == 0:
  echo "Skipping Nimony bindings test because nimony is unavailable"
else:
  let
    compiler = getCurrentCompilerExe()
    repo = currentSourcePath.parentDir.parentDir
    fixtures = currentSourcePath.parentDir / "fixtures/nimony_bindings"
    build = createTempDir("binny-nimony-bindings-", "")
    library = build / (DynlibFormat % "producer")
    consumer = build / ("consumer" & ExeExt)
  var passed = false
  defer:
    if passed:
      removeDir(build)
    else:
      echo "Nimony binding fixture retained at ", build

  run([
    compiler, "c", "--app:lib", "--mm:arc", "--nimMainPrefix:binnyTest_",
    "--path:" & repo, "--nimcache:" & (build / "nim2"),
    "-d:bindings:" & (build / "bindings.nim"), "-d:library:" & library,
    "--out:" & library, fixtures / "producer.nim",
  ])
  run([
    nimony, "c", "--path:" & build, "--nimcache:" & (build / "nimony"),
    "--out:" & consumer, fixtures / "consumer.nim",
  ])
  run([consumer])
  passed = true
