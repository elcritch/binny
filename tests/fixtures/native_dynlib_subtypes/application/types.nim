type
  Token* = object
    counter*: ptr int

  Base* = ref object of RootObj
    name*: string
    secret: string
    when defined(mismatchedSubtypeLayout):
      differentLayout*: int
    token*: Token

  ProducerChild* = ref object of Base
    data*: string
    extra*: Token

proc `=destroy`*(x: Token) =
  if x.counter != nil:
    inc x.counter[]

proc `secret=`*(x: Base, value: string) =
  x.secret = value

proc secretLen*(x: Base): int =
  x.secret.len

var nilQueries*: int
proc isNil*(x: Base): bool =
  inc nilQueries
  system.isNil(x)

method number*(x: Base): int {.base, raises: [].} =
  1

type UnusedChoice* = enum
  firstChoice, secondChoice
