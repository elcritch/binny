import binny/native_dynlib/declarations

let contract* = "second"

registerPublicNativeNim(contract):
  template projectedContract*(): int = 73
