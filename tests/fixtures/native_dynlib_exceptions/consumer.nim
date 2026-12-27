import std/assertions
import exceptions_abi
import portable/handles

block borrowed_operators:
  doAssert BorrowedIndex(2) == BorrowedIndex(2)
  doAssert not (BorrowedIndex(2) == BorrowedIndex(3))
  doAssert $(BorrowedIndex(2) + BorrowedIndex(3)) == "5"
  doAssert LocalIndex(4) == LocalIndex(4)
  doAssert $(LocalIndex(4) + LocalIndex(5)) == "9"
  doAssert ExternalValue(amount: 2) == ExternalValue(amount: 2)
  doAssert producerOnly(5) == 105
  doAssert RangeIndex(6) == RangeIndex(6)
  doAssert $RangeIndex(6) == "6"

block explicit_comparison_order_and_exceptions:
  doAssert (OrderedValue(2) >= OrderedValue(3)) == 23
  doAssert (OrderedValue(3) >= OrderedValue(2)) == 32
  doAssertRaises ValueError:
    discard OrderedValue(-1) >= OrderedValue(2)

doAssert doubleValue(21) == 42
doAssert maybeText(false) == "text ok"
doAssert externalDouble(6) == 12
doAssert identityValue(ExternalValue(amount: 9)).amount == 9

block typed_exception:
  var caught = false
  try:
    discard failValue("bridge value")
  except ValueError as error:
    caught = true
    doAssert error.msg == "bridge value"
  doAssert caught
  doAssert maybeText(false) == "text ok"

block raising_imported_default:
  var caught = false
  try:
    failAfter()
  except ValueError as error:
    caught = true
    doAssert error.msg == "250 42"
  doAssert caught

block raising_library_default:
  doAssert positionValue() == 42
  doAssert positionValue(7) == 7
  doAssert defaultPosition("overload") == "overload"
  var caught = false
  try:
    discard failingPosition()
  except ValueError as error:
    caught = true
    doAssert error.msg == "default failed"
  doAssert caught
  doAssert positionValue() == 42

block managed_result_failure:
  doAssertRaises ValueError:
    discard maybeText(true)

block aggregate_result:
  let batch = readBatch(false)
  doAssert batch.heading == "batch" and batch.values == @["one", "two", "three"]
  doAssertRaises ValueError:
    discard readBatch(true)

block mutation_before_failure:
  var value = 0
  try:
    mutateThenFail(value)
  except ValueError as error:
    doAssert error.msg == "mutation failed"
  doAssert value == 41

block raising_varargs:
  doAssert sumPositive() == 0
  doAssert sumPositive(ExternalValue(amount: 2), ExternalValue(amount: 3)) == 5
  doAssertRaises ValueError:
    discard sumPositive(ExternalValue(amount: -1))

block bool_defaults:
  doAssert flagText() == "fkBold true false"
  doAssert flagText(fkPlain, false, true) == "fkPlain false true"

block converted_varargs:
  # The bindings keep each conversion routine, which runs at the call site.
  doAssert sumPositive(2, ExternalValue(amount: 3), 4) == 9
  doAssertRaises ValueError:
    discard sumPositive(-1)
  doAssert joinTexts(1, "a", true) == "1atrue"

block wildcard_generic_instance:
  doAssert firstValue([6, 7]) == 6

block same_position_generic_overloads:
  doAssert sharedValue(5) == 15
  doAssert sharedValue(@[6]) == 26
  doAssert sharedValue([7], 30) == 37
  var value = 8.0
  doAssert sharedValue(addr value) == 48

block cross_module_inline_instances:
  doAssert inlineDirect(20) == 21
  doAssert inlineIncluded(20) == 22

block inferred_effect:
  try:
    inferredFailure()
  except ValueError as error:
    doAssert error.msg == "inferred failure"

block borrowed_result:
  borrowedValue(false) = 11
  doAssert borrowedValue(false) == 11
  try:
    borrowedValue(true) = 12
  except ValueError as error:
    doAssert error.msg == "borrow failed"
  doAssert borrowedValue(false) == 11

when declared(valuesThenFail):
  block iterator_exception:
    var values: seq[int]
    try:
      for value in valuesThenFail():
        values.add value
    except ValueError as error:
      doAssert error.msg == "iterator failed"
    doAssert values == @[1, 2]

when declared(closureValuesThenFail):
  block closure_iterator_exception:
    var values: seq[int]
    doAssertRaises ValueError:
      for value in closureValuesThenFail():
        values.add value
    doAssert values == @[3]

block repeated_failures:
  for index in 0 ..< 5:
    try:
      discard failValue("failure " & $index)
    except ValueError as error:
      doAssert error.msg == "failure " & $index

doAssert doubleValue(5) == 10

block named_pointer_object:
  var payload: typeof(default(ExternalHandle)[])
  payload.marker = 17
  payload.token = 25
  let handle: ExternalHandle = handleValue(addr payload)
  doAssert handle == addr payload
  doAssert handleMarker(handle) == 42
  doAssert handleValue(nil) == nil
  doAssert localHandleValue(nil) == nil
  static:
    doAssert sizeof(LocalHandle) == sizeof(pointer)
    doAssert not compiles(default(LocalHandle)[].token)
