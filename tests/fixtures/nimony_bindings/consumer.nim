import std/assertions
import bindings

try:
  assert destroyedCount() == 0
  block:
    var original = newCounter(0)
    let counter = move original
    assert not counter.positive()
    assert counter.advance(CounterId(5)) == 5
    try:
      discard counter.advance(CounterId(-1))
      assert false
    except ref BinnyError as error:
      assert error.msg == "negative amount"
    assert counter.positive()
    assert counter.advance(CounterId(2)) == 7
    assert destroyedCount() == 0
  assert destroyedCount() == 1

  let label = newLabel()
  assert label.labelLength() == 14
  label.clearLabel()
  assert label.labelLength() == 0

  try:
    discard positive(default(Counter))
    assert false
  except ref BinnyError as error:
    assert error.msg == "empty Binny handle"
except ref BinnyError:
  assert false
