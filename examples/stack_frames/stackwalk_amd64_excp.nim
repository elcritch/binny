import binny/sframe/stacktrace_override
import system/stacktraces
import std/[strformat, strutils]

proc deep0() {.noinline.} =
  # Print stacktrace using Nim's built-in API (overridden to use SFrame)
  echo "Nim getStackTrace() output:"
  for i in 1..10:
    echo "i: ", $i
  raise newException(ValueError, "error")

var depthSink {.volatile.}: int

template mkDeep(procName, nextName: untyped) =
  proc procName() {.noinline.} =
    nextName()
    inc depthSink

mkDeep(deep1, deep0)
#mkDeep(deep2, deep1)
#mkDeep(deep3, deep2)
#mkDeep(deep4, deep3)
#mkDeep(deep5, deep4)
#mkDeep(deep6, deep5)
mkDeep(deep7, deep1)

#proc deep1() {.noinline.} = deep0()
#proc deep2() {.noinline.} = deep1()
#proc deep3() {.noinline.} = deep2()
#proc deep4() {.noinline.} = deep3()
#proc deep5() {.noinline.} = deep4()
#proc deep6() {.noinline.} = deep5()
#proc deep7() {.noinline.} = deep6()

when isMainModule:
  # This will print our override-derived backtrace
  deep7()
