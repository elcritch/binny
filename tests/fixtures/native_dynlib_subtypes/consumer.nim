import subtypes_abi
from types import Token, nilQueries, number
type ConsumerProtocol = ref object of ExternalBase
type ConsumerChild = ref object of Base
  child: string
  extra: Token

method number(x: ConsumerChild): int {.raises: [].} =
  2

proc exercise() =
  doAssert callNumber(makeContentView()) == 81
  static:
    doAssert not declared(PrivateContentView)
    doAssert not declared(contentView)
  var baseCount, childCount: int
  block:
    var prod = make(addr baseCount, addr childCount)
    doAssert prod of ProducerChild
    doAssert isProducer(prod)
    doAssert name(prod) == "base"
    doAssert ProducerChild(prod).data == "child"
    block:
      let child: Base = roundtripChild(ProducerChild(prod))
      doAssert child of ProducerChild
    hold(prod)
    prod = nil
    doAssert baseCount == 0 and childCount == 0
    release()
    doAssert baseCount == 1 and childCount == 1
  baseCount = 0
  childCount = 0
  block:
    var local: Base = ConsumerChild(
      name: "hello",
      child: "derived",
      token: Token(counter: addr baseCount),
      extra: Token(counter: addr childCount),
    )
    doAssert local of ConsumerChild
    doAssert not isProducer(local)
    doAssert name(local) == "hello"
    doAssert number(local) == 2
    when defined(subtypeVtables):
      doAssert callNumber(local) == 2
    else:
      doAssert callNumber(local) == 1
    setSecret(local, "private inherited storage")
    doAssert secretLength(local) == 25
    block:
      let again = roundtrip(local)
      doAssert again of ConsumerChild
      doAssert ConsumerChild(again).child == "derived"
    hold(local)
    local = nil
    doAssert baseCount == 0 and childCount == 0
    release()
    doAssert baseCount == 1 and childCount == 1

exercise()
doAssert not ConsumerProtocol().isNil

block:
  var empty: Base
  hold(empty)
  doAssert roundtrip(empty).isNil
  release()
block:
  var baseCount, childCount: int
  var hidden = makeHidden(addr baseCount, addr childCount)
  var base: Base = hidden
  doAssert name(base) == "hidden"
  doAssert base of Hidden
  doAssert not (Base(nil) of Hidden)
  doAssert toOpaque(Base(nil), Hidden).isNil
  block:
    let before = nilQueries
    let roundtripHidden = toOpaque(base, Hidden)
    doAssert not roundtripHidden.isNil
    doAssert nilQueries == before
  try:
    discard toOpaque(Base(ConsumerChild()), Hidden)
    doAssert false
  except ObjectConversionDefect:
    discard
  hold(base)
  hidden = default(Hidden)
  base = nil
  doAssert baseCount == 0 and childCount == 0
  release()
  doAssert baseCount == 1 and childCount == 1
