import viewbase

type Control* = ref object of View
  xEnabled*: bool = true
  xAction: string

proc action*(control: Control): string =
  control.xAction

proc `action=`*(control: Control, action: string) =
  control.xAction = action
