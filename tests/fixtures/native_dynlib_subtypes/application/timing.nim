import std/times as clock

var timing_milliseconds: int64

proc recordTiming*(value: int64) {.raises: [].} =
  timing_milliseconds = value

proc lastTiming*(): int64 {.raises: [].} =
  timing_milliseconds

template withTiming*(
    body: untyped, delay: clock.Duration = clock.initDuration(milliseconds = 5)
): untyped =
  recordTiming(clock.inMilliseconds(delay))
  try:
    body
  finally:
    recordTiming(-1)

template unselectedTiming*(): int64 =
  lastTiming()

proc privateTiming(): int64 =
  lastTiming()

template usesPrivateTiming*(): int64 =
  privateTiming()


iterator timingOffsets*(count: int): int64 =
  let milliseconds = lastTiming()
  for offset in 0 ..< count:
    yield milliseconds + int64(offset)
