type DefaultPoint* = object
  x*, y*: float32

const InitialPoint* = DefaultPoint(x: 3.0'f32, y: 5.0'f32)

func offset*(value: int16, extra = 7'i16): int = int(value + extra)
func offset*(value: int, extra = 200): int = value + extra
