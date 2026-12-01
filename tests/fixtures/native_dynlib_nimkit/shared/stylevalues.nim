## Like merenda's stylevalues: a value module consumers can compile.
type
  StyleRole* = enum
    srView
    srButton
    srTableView
    srRowItem

  StyleInsets* = object
    amount*: float
    role*: StyleRole

  StyleRoles* = set[StyleRole]
  StyleScale* = distinct float

  StyleUnit* {.pure.} = enum
    suPoint
    suPixel

  StyleValue*[T] = object
    value*: T

  UnusedStyleValue*[T] = object
    value*: T

const DefaultInset* = 2.5

proc insets*(amount = DefaultInset, role = srView, scale = StyleScale(1.0),
    unit = StyleUnit.suPoint): StyleInsets =
  let factor = if unit == StyleUnit.suPoint: 1.0 else: 2.0
  StyleInsets(amount: amount * float(scale) * factor, role: role)

proc defaultDuration*(seconds = 0.5): float = seconds

proc styledDuration*(value = StyleInsets(amount: 3, role: srView)): float =
  value.amount
