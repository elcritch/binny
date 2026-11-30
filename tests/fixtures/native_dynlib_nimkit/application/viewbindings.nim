## As merenda's viewbindings.nim: a public scope whose private table holds a
## private Responder subclass.
import std/tables
import responders

type
  BindingOptions* = object
    preview*: bool

  Binding = ref object of Responder
    key: string

  BindingScope* = ref object of Responder
    bindings: Table[string, Binding]
    preview: bool

proc newBindingScope*(options: BindingOptions): BindingScope =
  result = BindingScope(preview: options.preview)
  result.bindings["root"] = Binding(key: "root")

proc bindingCount*(scope: BindingScope): int =
  scope.bindings.len
