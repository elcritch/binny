## Uses only generated stand-ins: the producer modules are not on the path.
import subtypes_abi

type
  Counter = object
    hits: ptr int
  Panel = ref object of ProducerChild
    title: string
    counter: Counter

proc `=destroy`(x: Counter) =
  if x.hits != nil: inc x.hits[]

proc producerObjects() =
  var baseCount, childCount: int
  var prod = make(addr baseCount, addr childCount)
  doAssert prod of ProducerChild
  doAssert not (prod of Panel)
  doAssert prod.name == "base"
  doAssert ProducerChild(prod).data == "child"
  prod.name = "renamed"
  doAssert name(prod) == "renamed"
  doAssertRaises(ObjectConversionDefect):
    discard Panel(prod)
  hold(prod)
  prod = nil
  doAssert baseCount == 0 and childCount == 0
  release()
  doAssert baseCount == 1 and childCount == 1

proc consumerObjects() =
  var panelCount: int
  block:
    var local: Base = Panel(
      name: "hello", data: "derived", title: "inspector",
      counter: Counter(hits: addr panelCount))
    doAssert local of Panel and local of ProducerChild
    doAssert isProducer(local), "the producer sees a consumer Panel as its ProducerChild"
    doAssert name(local) == "hello"
    setSecret(local, "private inherited storage")
    doAssert secretLength(local) == 25
    block:
      let again = roundtrip(local)
      doAssert again of Panel
      doAssert Panel(again).title == "inspector"
      doAssert roundtripChild(ProducerChild(again)).data == "derived"
    hold(local)
    local = nil
    doAssert panelCount == 0
    release()
    doAssert panelCount == 1
  block:
    let local = Panel(title: "local", counter: Counter(hits: addr panelCount))
    setSecret(local, "released by the consumer")
  doAssert panelCount == 2

proc opaqueDescendants() =
  var baseCount, childCount: int
  proc inspect(baseCount, childCount: ptr int) =
    let base: Base = makeHidden(baseCount, childCount)
    doAssert base.name == "hidden"
    doAssert base of Hidden
    doAssert not (Base(Panel()) of Hidden)
    doAssert not toOpaque(base, Hidden).isNil
  inspect(addr baseCount, addr childCount)
  doAssert baseCount == 1 and childCount == 1

# The test adds these declarations to the producer before building.
type Sheet = ref object of Base
  title: string

proc mirroredFields() =
  # A literal default, container fields and a private 32-byte aligned field.
  let sheet = Sheet(labels: @["a", "b"], levels: [1, 2, 3], title: "t")
  doAssert sheet.name == "producer-default"
  doAssert labelCount(sheet) == 2
  doAssert sheet.levels[2] == 3
  setSecret(sheet, "aligned neighbour")
  doAssert secretLength(sheet) == 17

proc reproducedDefaults() =
  let sheet = Sheet()
  doAssert sheet.state == secondChoice
  doAssert sheet.number == 7
  doAssert sheet.pointerField.isNil
  doAssert $sheet.state == "Second choice"
  doAssert sheet.choices == {firstChoice, secondChoice}
  doAssert sheet.flags == {flagA, flagC}
  doAssert hasFlag(sheet, flagC) and not hasFlag(sheet, flagB)
  doAssert $flagC == "see"

proc relocatedDeclarations() =
  doAssert sizeof(UnusedChoice) == 8
  doAssert choice() == secondChoice
  let child = makeAliasChild()
  doAssert child of AliasChild
  doAssert Base(child).name == "alias" and child.note == "via alias"

producerObjects()
consumerObjects()
opaqueDescendants()
mirroredFields()
reproducedDefaults()
relocatedDeclarations()
echo "stand-in consumer OK"
