import agents

type Responder* = ref object of DynamicAgent
  xBackRefs*: seq[string]
  xNextResponder: Responder
  xFocusable: bool

proc nextResponder*(responder: Responder): Responder =
  responder.xNextResponder

proc `nextResponder=`*(responder, next: Responder) =
  responder.xNextResponder = next
