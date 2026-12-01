## Like merenda's stylevalues: a value module consumers can compile.
type StyleRole* = enum
  srView
  srButton
  srTableView
  srRowItem

proc defaultDuration*(): float = 0.5
