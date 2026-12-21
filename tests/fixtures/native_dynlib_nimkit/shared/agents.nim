## Plays the role of sigils' `DynamicAgent`: a dependency both images
## compile, whose objects carry implementations the library calls.
import std/tables
import binny/native_dynlib/typeidentity

type
  Selection*[T] = object
    value*: T

const agentTypeSource {.strdefine.} = currentSourcePath()

binnyNamedTypesDeclaredIn(agentTypeSource, ["Agent", "DynamicAgent"]):
  type
    Agent* = ref object of RootObj
    AgentMethod* = proc(agent: DynamicAgent): string {.nimcall.}
    DynamicAgent* = ref object of Agent
      methods: Table[string, AgentMethod]

proc implement*(agent: DynamicAgent, name: string, handler: AgentMethod) =
  agent.methods[name] = handler

proc call*(agent: DynamicAgent, name, fallback: string): string =
  if name in agent.methods: agent.methods[name](agent) else: fallback
