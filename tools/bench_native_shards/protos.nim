## Stand-in for a sigils-like protocol runtime that consumers compile.
import std/tables
export tables

type
  ProtocolRequirement* = object
    name*, signature*: string
    params*: seq[string]
    optional*: bool
  ProtocolSignal* = object
    name*, signature*: string
  ProtocolSlot* = object
    name*, signature*: string
    handler*: proc(x: int): int {.nimcall.}
  SigilProtocol* = object
    requirements*: seq[ProtocolRequirement]
    signals*: seq[ProtocolSignal]
    slots*: seq[ProtocolSlot]
    lookup*: Table[string, int]

proc req*(name, signature: string, params: seq[string], optional: bool): ProtocolRequirement =
  ProtocolRequirement(name: name, signature: signature, params: params, optional: optional)
proc signal*(name, signature: string): ProtocolSignal =
  ProtocolSignal(name: name, signature: signature)
proc slot*(name, signature: string): ProtocolSlot =
  ProtocolSlot(name: name, signature: signature)

proc initProtocol*(requirements: openArray[ProtocolRequirement],
    signals: openArray[ProtocolSignal], slots: openArray[ProtocolSlot]): SigilProtocol =
  result.requirements = @requirements
  result.signals = @signals
  result.slots = @slots
  for i, r in requirements:
    result.lookup[r.name] = i
